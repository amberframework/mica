require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# A peer with an open stream 1 whose response headers have gone out.
private def peer_with_open_stream(limits : H2::ConnectionLimits = H2::ConnectionLimits::PUBLIC_SERVER) : Peer
  peer = Peer.new(limits: limits)
  peer.frames
  peer.request(1, end_stream: false)
  peer.connection.send_headers(1, C.response)
  peer.frames
  peer
end

describe Mica::HTTP2::Connection do
  describe "#send_data_as_one_frame" do
    it_satisfies "H2-API-single-write", "queues the head and the body as the payload of one DATA frame" do
      peer = peer_with_open_stream
      window = peer.connection.local_flow_control_window(1)
      peer.connection.send_data_as_one_frame(1, Bytes[0x81, 0x05], "hello".to_slice).should be_true
      peer.frames.should eq [H2::DataFrame.new(1_u32, Bytes[0x81, 0x05, 0x68, 0x65, 0x6c, 0x6c, 0x6f])] of H2::Frame
      peer.connection.local_flow_control_window(1).should eq window - 7
    end

    it_satisfies "H2-API-single-write", "ends the stream when asked" do
      peer = peer_with_open_stream
      peer.connection.send_data_as_one_frame(1, Bytes[0x88, 0x00], Bytes.empty, end_stream: true).should be_true
      peer.frames.should eq [H2::DataFrame.new(1_u32, Bytes[0x88, 0x00], end_stream: true)] of H2::Frame
      expect_raises(H2::StreamClosedError) { peer.connection.send_data(1, "late".to_slice) }
    end

    it_satisfies "H2-API-single-write", "queues nothing and returns false when the payload is over the peer's max frame size" do
      peer = peer_with_open_stream
      body = Bytes.new(H2::DEFAULT_MAX_FRAME_SIZE)
      peer.connection.send_data_as_one_frame(1, Bytes[0x82, 0x7e], body).should be_false
      peer.connection.outbound_bytes.should eq 0
    end

    it_satisfies "H2-API-single-write", "queues nothing and returns false when the stream window is smaller than the payload" do
      peer = peer_with_open_stream
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 4_u32)]))
      peer.frames
      peer.connection.send_data_as_one_frame(1, Bytes[0x81, 0x05], "hello".to_slice).should be_false
      peer.connection.outbound_bytes.should eq 0
      peer.connection.local_flow_control_window(1).should eq 4
    end

    it_satisfies "H2-API-single-write", "queues nothing and returns false when the outbound queue limit would be passed" do
      peer = peer_with_open_stream(H2::ConnectionLimits.custom(max_outbound_queue_bytes: 16))
      peer.connection.send_data_as_one_frame(1, Bytes[0x81, 0x05], "hello".to_slice).should be_true
      peer.connection.send_data_as_one_frame(1, Bytes[0x81, 0x05], "hello".to_slice).should be_false
      peer.frames.size.should eq 1
    end
  end

  describe "#exchange_outbound" do
    it_satisfies "H2-API-single-write", "returns the queued bytes in their own buffer and queues later frames into the given one" do
      peer = peer_with_open_stream
      peer.connection.send_data(1, "first".to_slice)
      idle = IO::Memory.new
      taken = peer.connection.exchange_outbound(idle)
      C.bytes(H2::DataFrame.new(1_u32, "first".to_slice)).should eq taken.to_slice
      peer.connection.outbound_bytes.should eq 0
      peer.connection.send_data(1, "second".to_slice)
      idle.to_slice.should eq C.bytes(H2::DataFrame.new(1_u32, "second".to_slice))
      taken.clear
      peer.connection.exchange_outbound(taken).should be idle
    end

    it_satisfies "H2-API-single-write", "refuses a buffer that holds bytes" do
      peer = peer_with_open_stream
      expect_raises(ArgumentError) { peer.connection.exchange_outbound(IO::Memory.new("x")) }
    end
  end
end
