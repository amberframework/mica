require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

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
