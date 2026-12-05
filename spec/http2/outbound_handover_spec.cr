require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Queues a response on a new stream *stream_id* of *peer*, with *body_bytesize*
# bytes of DATA.
private def queue_response(peer : Peer, stream_id : Int32, body_bytesize : Int32 = 4) : Nil
  peer.request(stream_id)
  peer.connection.send_headers(stream_id, C.response)
  peer.connection.send_data(stream_id, Bytes.new(body_bytesize, 'b'.ord.to_u8), end_stream: true)
end

describe Mica::HTTP2::Connection do
  describe "#take_outbound" do
    it_satisfies "H2-API-outbound-handover", "hands over the bytes data_to_send would return, and nil once none are queued" do
      plain = Peer.new
      handed = Peer.new
      plain.frames
      handed.frames
      [plain, handed].each { |peer| queue_response(peer, 1) }
      expected = plain.connection.data_to_send
      buffer = handed.connection.take_outbound
      buffer.should_not be_nil
      buffer.not_nil!.to_slice.should eq expected
      handed.connection.outbound_bytes.should eq 0
      handed.connection.take_outbound.should be_nil
    end

    it_satisfies "H2-API-outbound-handover", "queues frames sent after the take in another buffer" do
      peer = Peer.new
      peer.frames
      queue_response(peer, 1)
      buffer = peer.connection.take_outbound.not_nil!
      before = buffer.to_slice.dup
      queue_response(peer, 3)
      buffer.to_slice.should eq before
      later = peer.connection.take_outbound.not_nil!
      later.should_not be buffer
      list_of_frames = [] of H2::Frame
      H2::FrameParser.new(limits: C::PEER_FRAME_LIMITS, expect_preface: false).feed(later.to_slice) { |frame| list_of_frames << frame }
      list_of_frames.map(&.stream_id).uniq.should eq [3_u32]
    end
  end

  describe "#give_back_outbound" do
    it_satisfies "H2-API-outbound-handover", "reuses a handed-back buffer, so two buffers take turns" do
      peer = Peer.new
      peer.frames
      list_of_buffers = [] of IO::Memory
      4.times do |index|
        queue_response(peer, 1 + index * 2)
        buffer = peer.connection.take_outbound.not_nil!
        list_of_buffers << buffer
        peer.connection.give_back_outbound(buffer)
      end
      list_of_buffers.map(&.object_id).uniq.size.should eq 2
      list_of_buffers[2].should be list_of_buffers[0]
      list_of_buffers[3].should be list_of_buffers[1]
    end

    it_satisfies "H2-API-outbound-handover", "lets go of a buffer grown past RETAINED_BUFFER_BYTESIZE" do
      peer = Peer.new
      peer.frames
      queue_response(peer, 1, H2::Connection::RETAINED_BUFFER_BYTESIZE + 1)
      large = peer.connection.take_outbound.not_nil!
      peer.connection.give_back_outbound(large)
      queue_response(peer, 3)
      peer.connection.give_back_outbound(peer.connection.take_outbound.not_nil!)
      queue_response(peer, 5)
      peer.connection.take_outbound.not_nil!.should_not be large
    end

    it_satisfies "H2-API-outbound-handover", "swaps a kept buffer that grew to 4,096 bytes for one a byte under the collector's page" do
      peer = Peer.new
      peer.frames
      # About 3 KiB queued: IO::Memory grows to 4,096 bytes of capacity.
      queue_response(peer, 1, 3_000)
      grown = peer.connection.take_outbound.not_nil!
      grown.@capacity.should eq 4_096
      peer.connection.give_back_outbound(grown)
      peer.connection.retained_bytesize.should be <= peer.connection.max_retained_bytesize
      queue_response(peer, 3)
      peer.connection.give_back_outbound(peer.connection.take_outbound.not_nil!)
      queue_response(peer, 5)
      spare = peer.connection.take_outbound.not_nil!
      spare.should_not be grown
      spare.@capacity.should eq H2::Connection::RETAINED_BUFFER_BYTESIZE
    end

    it_satisfies "H2-API-outbound-handover", "lets go of a buffer handed back while a spare is held" do
      peer = Peer.new
      peer.frames
      queue_response(peer, 1)
      first = peer.connection.take_outbound.not_nil!
      queue_response(peer, 3)
      second = peer.connection.take_outbound.not_nil!
      peer.connection.give_back_outbound(first)
      peer.connection.give_back_outbound(second)
      queue_response(peer, 5)
      peer.connection.give_back_outbound(peer.connection.take_outbound.not_nil!)
      queue_response(peer, 7)
      peer.connection.take_outbound.not_nil!.should be first
    end
  end
end
