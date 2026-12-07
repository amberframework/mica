require "./connection_support"
require "wait_group"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# The types of *object*'s instance variables: nothing public tells a lock
# taken from none.
private def types_of_fields(object : T) : Array(String) forall T
  {{ T.instance_vars.map(&.type.stringify) }}
end

describe Mica::HTTP2::OutboundBin do
  it_satisfies "H2-API-reuse", "gives back the buffer it took last, cleared" do
    bin = H2::OutboundBin.new
    buffer = bin.take
    buffer.write("queued".to_slice)
    bin.give_back(buffer)
    taken_again = bin.take
    taken_again.should be(buffer)
    taken_again.size.should eq 0
  end

  it_satisfies "H2-API-reuse", "keeps no buffer grown past RETAINED_BUFFER_BYTESIZE" do
    bin = H2::OutboundBin.new
    buffer = bin.take
    buffer.write(Bytes.new(H2::Connection::RETAINED_BUFFER_BYTESIZE + 1))
    bin.give_back(buffer)
    bin.count_of_idle_buffers.should eq 0
  end

  it_satisfies "H2-API-reuse", "keeps at most MAX_IDLE_BUFFERS idle buffers" do
    bin = H2::OutboundBin.new
    (H2::OutboundBin::MAX_IDLE_BUFFERS + 3).times { bin.give_back(IO::Memory.new) }
    bin.count_of_idle_buffers.should eq H2::OutboundBin::MAX_IDLE_BUFFERS
  end

  it_satisfies "H2-API-outbound-bin-lock-free", "holds no lock" do
    bin = H2::OutboundBin.new
    types_of_fields(bin).should eq ["Array(Mica::HTTP2::OutboundBin::Slot)"]
    types_of_fields(bin.@list_of_slots.first).should eq ["Atomic(IO::Memory | Nil)"]
  end

  it_satisfies "H2-API-outbound-bin-lock-free", "hands a buffer to one taker only until it is given back" do
    bin = H2::OutboundBin.new
    bin.give_back(IO::Memory.new)
    first = bin.take
    second = bin.take
    second.should_not be(first)
    bin.count_of_idle_buffers.should eq 0
    # Both come back, so the next two takes make no buffer.
    bin.give_back(first)
    bin.give_back(second)
    bin.count_of_idle_buffers.should eq 2
    [bin.take, bin.take].map(&.object_id).sort!.should eq [first, second].map(&.object_id).sort!
  end

  it_satisfies "H2-API-outbound-bin-lock-free", "reuses two buffers out at once, allocating nothing" do
    bin = H2::OutboundBin.new
    2.times { bin.give_back(IO::Memory.new) }
    before = GC.stats.total_bytes
    10_000.times do
      header_block = bin.take
      outbound = bin.take
      bin.give_back(header_block)
      bin.give_back(outbound)
    end
    allocated = GC.stats.total_bytes - before
    # Under 1 byte a round: no round allocates. The count is process-wide,
    # and under -Dpreview_mt another thread's few bytes can land in it.
    allocated.should be < 10_000
  end

  it_satisfies "H2-API-outbound-bin-lock-free", "sends none of one connection's bytes from the next connection that gets its buffer" do
    bin = H2::OutboundBin::INSTANCE
    # Emptied, so both connections below share the buffers they give back.
    list_of_drained = Array.new(bin.count_of_idle_buffers) { bin.take }
    begin
      first = Peer.new
      second = Peer.new
      [first, second].each do |peer|
        peer.request(1)
        peer.connection.send_headers(1, C.response)
        peer.frames
      end
      first.connection.send_data(1, Bytes.new(500, 'S'.ord.to_u8), end_stream: true)
      shared = first.connection.@outbound.should_not be_nil
      first.connection.data_to_send { }
      # Leave the bin only the buffer that carried the first connection's
      # frames, so the second connection queues its frame in that one.
      list_of_drained.concat(Array.new(bin.count_of_idle_buffers) { bin.take })
      list_of_drained.reject!(&.same?(shared))
      bin.give_back(shared)
      second.connection.send_data(1, "ok".to_slice, end_stream: true)
      second.connection.@outbound.should be(shared)
      expected = C.bytes(H2::DataFrame.new(1_u32, "ok".to_slice, end_stream: true))
      second.connection.data_to_send { |bytes| bytes.should eq expected }
    ensure
      list_of_drained.each { |drained| bin.give_back(drained) }
    end
  end

  # Execution contexts are on by default since Crystal 1.21, so the plain
  # spec run covers this; 1.19 and 1.20 need -Dpreview_mt -Dexecution_context.
  {% if flag?(:execution_context) || (compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) && !flag?(:preview_mt)) %}
    it_satisfies "H2-API-outbound-bin-lock-free", "gives each of 4 threads buffers no other thread holds" do
      bin = H2::OutboundBin.new
      context = Fiber::ExecutionContext::Parallel.new("outbound-bin-spec", 4)
      done = WaitGroup.new(4)
      count_of_wrong_buffers = Atomic(Int32).new(0)
      4.times do |index|
        marker = Bytes.new(16, (index + 1).to_u8)
        context.spawn do
          200_000.times do
            buffer = bin.take
            is_empty = buffer.size == 0
            buffer.write(marker)
            count_of_wrong_buffers.add(1) unless is_empty && buffer.to_slice == marker
            bin.give_back(buffer)
          end
        ensure
          done.done
        end
      end
      done.wait
      count_of_wrong_buffers.get.should eq 0
    end
  {% end %}

  it_satisfies "H2-API-reuse", "leaves an idle connection with no outbound buffer once its frames are taken" do
    peer = Peer.new
    peer.frames
    peer.request(1)
    peer.connection.send_headers(1, C.response)
    peer.connection.send_data(1, "body".to_slice, end_stream: true)
    peer.connection.outbound_bytes.should be > 0
    peer.connection.data_to_send { }
    peer.connection.@outbound.should be_nil
    peer.connection.outbound_bytes.should eq 0
  end
end

describe "Mica::HTTP2::Connection#data_to_send without a block" do
  it_satisfies "H2-API-reuse", "returns a copy the caller owns and gives its buffer back to OutboundBin" do
    bin = H2::OutboundBin::INSTANCE
    list_of_drained = Array.new(bin.count_of_idle_buffers) { bin.take }
    begin
      peer = Peer.new
      peer.frames
      peer.request(1)
      peer.connection.send_headers(1, C.response)
      idle_before = bin.count_of_idle_buffers
      bytes = peer.connection.data_to_send
      kept = bytes.dup
      bin.count_of_idle_buffers.should eq idle_before + 1
      peer.connection.@outbound.should be_nil
      # Frames queued next go to a buffer from the bin; the bytes returned
      # before are the caller's and stay as they were.
      peer.connection.send_data(1, "later".to_slice, end_stream: true)
      bytes.should eq kept
    ensure
      list_of_drained.each { |buffer| bin.give_back(buffer) }
    end
  end
end
