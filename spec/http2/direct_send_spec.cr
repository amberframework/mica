require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# A server peer whose stream 1 has a request (still open on the client's
# side unless *request_ends_stream*) and its response headers sent, with
# every queued frame taken.
private def peer_with_open_response(request_ends_stream : Bool = false) : Peer
  peer = Peer.new
  peer.request(1, end_stream: request_ends_stream)
  peer.connection.send_headers(1, C.response)
  peer.frames
  peer
end

# The windows and queue a refused call must leave as they were.
private def send_state(connection : H2::Connection, stream_id : Int32) : {Int64?, Int64, Int32, H2::StreamState}
  {connection.stream_send_window(stream_id), connection.connection_send_window, connection.outbound_bytes,
   connection.stream_state(stream_id)}
end

# Asks for a header of *payload_bytesize* bytes on *stream_id* and checks
# the call is refused with nothing changed, the header bytes included.
private def expect_refused(connection : H2::Connection, stream_id : Int32, payload_bytesize : Int32) : Nil
  before = send_state(connection, stream_id)
  header = Bytes.new(H2::FRAME_HEADER_SIZE, 0xAA_u8)
  connection.take_data_frame_header_for_direct_send(stream_id, payload_bytesize, header).should be_false
  send_state(connection, stream_id).should eq before
  header.all?(0xAA_u8).should be_true
end

# Takes a header for *payload* on *stream_id* and returns the frame the
# header and payload make on the wire.
private def directly_sent_frame(connection : H2::Connection, stream_id : Int32, payload : Bytes,
                                end_stream : Bool = false) : H2::DataFrame
  header = Bytes.new(H2::FRAME_HEADER_SIZE)
  connection.take_data_frame_header_for_direct_send(stream_id, payload.size, header, end_stream: end_stream).should be_true
  wire = IO::Memory.new
  wire.write(header)
  wire.write(payload)
  list_of_frames = C.frames_of(wire.to_slice)
  list_of_frames.size.should eq 1
  list_of_frames.first.as(H2::DataFrame)
end

describe Mica::HTTP2::Connection do
  describe "#take_data_frame_header_for_direct_send" do
    it_satisfies "H2-API-direct-send", "writes the header of one DATA frame and debits both windows by the payload size exactly" do
      peer = peer_with_open_response
      connection = peer.connection
      connection_window = connection.connection_send_window
      payload = Bytes.new(2_508) { |index| index.to_u8! }

      frame = directly_sent_frame(connection, 1, payload)

      frame.stream_id.should eq 1_u32
      frame.data.should eq payload
      frame.end_stream?.should be_false
      connection.stream_send_window(1).should eq 65_535 - 2_508
      connection.connection_send_window.should eq connection_window - 2_508
      connection.outbound_bytes.should eq 0
      connection.stream_state(1).should eq H2::StreamState::Open
    end

    it_satisfies "H2-API-direct-send", "takes a header for an empty payload, which costs no window" do
      connection = peer_with_open_response.connection
      connection_window = connection.connection_send_window
      directly_sent_frame(connection, 1, Bytes.empty).data.should be_empty
      connection.connection_send_window.should eq connection_window
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, a stream that is unknown, closed or has sent no headers" do
      peer = Peer.new
      connection = peer.connection
      expect_refused(connection, 1, 10)
      peer.request(1, end_stream: false)
      peer.frames
      expect_refused(connection, 1, 10)
      connection.send_headers(1, C.response, end_stream: true)
      peer.frames
      connection.stream_state(1).should eq H2::StreamState::HalfClosedLocal
      expect_refused(connection, 1, 10)
      peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      connection.stream_state(1).should eq H2::StreamState::Closed
      expect_refused(connection, 1, 10)
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, a payload over the peer's SETTINGS_MAX_FRAME_SIZE" do
      connection = peer_with_open_response.connection
      connection.peer_max_frame_size.should eq H2::DEFAULT_MAX_FRAME_SIZE
      expect_refused(connection, 1, H2::DEFAULT_MAX_FRAME_SIZE + 1)
      directly_sent_frame(connection, 1, Bytes.new(H2::DEFAULT_MAX_FRAME_SIZE)).data.size.should eq H2::DEFAULT_MAX_FRAME_SIZE
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, a payload over the stream's send window" do
      peer = peer_with_open_response
      connection = peer.connection
      # The connection window grows; only the stream's stays at 65,535.
      peer.send(H2::WindowUpdateFrame.new(0_u32, 1_000_000_u32))
      3.times { directly_sent_frame(connection, 1, Bytes.new(16_384)) }
      connection.stream_send_window(1).should eq 65_535 - 3 * 16_384
      expect_refused(connection, 1, 16_384)
      directly_sent_frame(connection, 1, Bytes.new(16_383))
      connection.stream_send_window(1).should eq 0
      expect_refused(connection, 1, 1)
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, a payload over the connection's send window" do
      peer = peer_with_open_response
      connection = peer.connection
      # The stream window grows; only the connection's stays at 65,535.
      peer.send(H2::WindowUpdateFrame.new(1_u32, 1_000_000_u32))
      3.times { directly_sent_frame(connection, 1, Bytes.new(16_384)) }
      connection.connection_send_window.should eq 65_535 - 3 * 16_384
      expect_refused(connection, 1, 16_384)
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, while a frame waits in the outbound queue" do
      peer = peer_with_open_response
      connection = peer.connection
      connection.ping("12345678".to_slice)
      connection.outbound_bytes.should be > 0
      expect_refused(connection, 1, 10)
      peer.frames
      directly_sent_frame(connection, 1, Bytes.new(10))
    end

    it_satisfies "H2-API-direct-send", "refuses, changing nothing, once the connection ended with an error" do
      peer = peer_with_open_response
      connection = peer.connection
      # A frame on stream 0 that must not be there ends the connection.
      peer.send(H2::DataFrame.new(0_u32, Bytes.new(1)))
      peer.frames
      expect_refused(connection, 1, 10)
    end

    it "raises on a header buffer shorter than a frame header, changing nothing" do
      connection = peer_with_open_response.connection
      before = send_state(connection, 1)
      expect_raises(ArgumentError) do
        connection.take_data_frame_header_for_direct_send(1, 10, Bytes.new(H2::FRAME_HEADER_SIZE - 1))
      end
      send_state(connection, 1).should eq before
    end

    it_satisfies "H2-API-direct-send", "with end_stream moves an open stream to half-closed (local), as send_data does" do
      connection = peer_with_open_response.connection
      directly_sent_frame(connection, 1, "bye".to_slice, end_stream: true).end_stream?.should be_true
      connection.stream_state(1).should eq H2::StreamState::HalfClosedLocal
      expect_refused(connection, 1, 1)
      expect_raises(H2::StreamClosedError) { connection.send_data(1, "late".to_slice) }
    end

    it_satisfies "H2-API-direct-send", "with end_stream closes a half-closed (remote) stream, as send_data does" do
      connection = peer_with_open_response(request_ends_stream: true).connection
      connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote
      directly_sent_frame(connection, 1, "bye".to_slice, end_stream: true)
      connection.stream_state(1).should eq H2::StreamState::Closed
      connection.open_stream_count.should eq 0
    end

    it_satisfies "H2-API-direct-send", "leaves send_data on the same stream the window it debited" do
      peer = peer_with_open_response
      connection = peer.connection
      peer.send(H2::WindowUpdateFrame.new(0_u32, 1_000_000_u32))
      3.times { directly_sent_frame(connection, 1, Bytes.new(16_384)) }
      # 65,535 - 49,152 = 16,383 bytes of stream window remain.
      connection.local_flow_control_window(1).should eq 16_383
      connection.send_data(1, Bytes.new(20_000)).should eq 16_383
      list_of_frames = peer.frames
      list_of_frames.sum { |frame| frame.as(H2::DataFrame).data.size }.should eq 16_383
      connection.stream_send_window(1).should eq 0
    end
  end
end
