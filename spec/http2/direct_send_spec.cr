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

# The id of the stream the connection would take a direct send on with no
# table lookup, or nil. Reads the core's private field: nothing public
# tells a lookup from none.
private def stream_id_used_last(connection : H2::Connection) : Int32?
  if stream = connection.@last_used_stream
    stream.id
  end
end

# A server peer with streams 1 and 3 open, each with response headers sent
# and every queued frame taken.
private def peer_with_two_open_responses : Peer
  peer = Peer.new
  peer.request(1, end_stream: false)
  peer.request(3, end_stream: false)
  peer.connection.send_headers(1, C.response)
  peer.connection.send_headers(3, C.response)
  peer.frames
  peer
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

    it "raises on a negative payload size, changing nothing" do
      connection = peer_with_open_response.connection
      before = send_state(connection, 1)
      header = Bytes.new(H2::FRAME_HEADER_SIZE, 0xAA_u8)
      expect_raises(ArgumentError) do
        connection.take_data_frame_header_for_direct_send(1, -1, header)
      end
      send_state(connection, 1).should eq before
      header.all?(0xAA_u8).should be_true
    end

    it_satisfies "H2-API-direct-send", "writes only the first 9 bytes of a longer header buffer" do
      connection = peer_with_open_response.connection
      header = Bytes.new(23) { |index| (100 + index).to_u8 }
      connection.take_data_frame_header_for_direct_send(1, 14, header).should be_true
      header[H2::FRAME_HEADER_SIZE..].should eq Bytes.new(14) { |index| (109 + index).to_u8 }
      wire = IO::Memory.new
      wire.write(header)
      frame = C.frames_of(wire.to_slice).first.as(H2::DataFrame)
      frame.data.should eq header[H2::FRAME_HEADER_SIZE..]
    end

    it_satisfies "H2-API-direct-send", "with end_stream can queue the connection WINDOW_UPDATE that closing the stream owes" do
      # The connection window is the smallest allowed, so a credit of half of
      # it (32,768 bytes) goes out as a WINDOW_UPDATE.
      peer = Peer.new(limits: H2::ConnectionLimits.custom(connection_window_size: H2::DEFAULT_WINDOW_SIZE.to_i32))
      connection = peer.connection
      # Stream 1 leaves 40,000 bytes unacknowledged when it closes; the core
      # keeps them for a late acknowledgment.
      peer.request(1, end_stream: false)
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_384)),
        H2::DataFrame.new(1_u32, Bytes.new(7_232), end_stream: true))
      connection.send_headers(1, C.response, end_stream: true)
      # Then `CLOSED_STREAMS_KEPT` - 1 streams each close with 1 byte unacknowledged.
      (H2::Connection::CLOSED_STREAMS_KEPT - 1).times do |index|
        stream_id = 3 + index * 2
        peer.request(stream_id, end_stream: false)
        peer.send(H2::DataFrame.new(stream_id.to_u32, Bytes.new(1), end_stream: true))
        connection.send_headers(stream_id, C.response, end_stream: true)
      end
      last_stream_id = 1 + H2::Connection::CLOSED_STREAMS_KEPT * 2
      peer.request(last_stream_id, end_stream: false)
      peer.send(H2::DataFrame.new(last_stream_id.to_u32, Bytes.new(1), end_stream: true))
      connection.send_headers(last_stream_id, C.response)
      peer.frames
      connection.outbound_bytes.should eq 0
      connection.stream_state(last_stream_id).should eq H2::StreamState::HalfClosedRemote

      # Closing this stream keeps its byte and drops stream 1's 40,000,
      # which the connection is credited in a WINDOW_UPDATE.
      directly_sent_frame(connection, last_stream_id, "bye".to_slice, end_stream: true)
      connection.stream_state(last_stream_id).should eq H2::StreamState::Closed
      connection.outbound_bytes.should be > 0
      list_of_updates = peer.frames.compact_map(&.as?(H2::WindowUpdateFrame))
      list_of_updates.map { |frame| {frame.stream_id, frame.increment} }.should eq [{0_u32, 40_000_u32}]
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

    context "with the stream it used last" do
      it_satisfies "H2-API-direct-send-lone-stream", "uses a lone stream call after call, allocating nothing" do
        peer = peer_with_open_response
        connection = peer.connection
        peer.send(H2::WindowUpdateFrame.new(0_u32, 1_000_000_u32), H2::WindowUpdateFrame.new(1_u32, 1_000_000_u32))
        header = Bytes.new(H2::FRAME_HEADER_SIZE)
        connection.take_data_frame_header_for_direct_send(1, 10, header).should be_true
        stream_id_used_last(connection).should eq 1
        before = GC.stats.total_bytes
        taken = 0
        10_000.times { taken += 1 if connection.take_data_frame_header_for_direct_send(1, 10, header) }
        allocated = GC.stats.total_bytes - before
        taken.should eq 10_000
        # Under 1 byte a call: no call allocates (the smallest allocation is
        # 16 bytes). The count is process-wide, and under -Dpreview_mt
        # another thread's few bytes can land in the window.
        allocated.should be < 10_000
        connection.stream_send_window(1).should eq 65_535 + 1_000_000 - 10_001 * 10
      end

      it_satisfies "H2-API-direct-send-lone-stream", "debits the stream asked for, not the one used last" do
        connection = peer_with_two_open_responses.connection
        stream_id_used_last(connection).should eq 3
        # Without the id check on the stream used last, stream 3 pays here.
        directly_sent_frame(connection, 1, Bytes.new(100)).stream_id.should eq 1_u32
        connection.stream_send_window(1).should eq 65_535 - 100
        connection.stream_send_window(3).should eq 65_535
        directly_sent_frame(connection, 3, Bytes.new(30)).stream_id.should eq 3_u32
        connection.stream_send_window(1).should eq 65_535 - 100
        connection.stream_send_window(3).should eq 65_535 - 30
        connection.connection_send_window.should eq 65_535 - 130
      end

      it_satisfies "H2-API-direct-send-lone-stream", "uses the stream opened last, and the stream it looked up after that" do
        peer = Peer.new
        connection = peer.connection
        stream_id_used_last(connection).should be_nil
        peer.request(1, end_stream: false)
        stream_id_used_last(connection).should eq 1
        peer.request(3, end_stream: false)
        stream_id_used_last(connection).should eq 3
        connection.send_headers(1, C.response)
        peer.frames
        directly_sent_frame(connection, 1, Bytes.new(5))
        stream_id_used_last(connection).should eq 1
        # A refused call on another open stream still makes it the one used last.
        expect_refused(connection, 3, 5)
        stream_id_used_last(connection).should eq 3
        # A stream that is not open leaves the one used last as it was.
        expect_refused(connection, 99, 5)
        stream_id_used_last(connection).should eq 3
      end

      it_satisfies "H2-API-direct-send-lone-stream", "forgets a stream that closes, and refuses it once the object serves the next stream" do
        peer = Peer.new
        peer.request(1, end_stream: true)
        connection = peer.connection
        connection.send_headers(1, C.response)
        peer.frames
        directly_sent_frame(connection, 1, "bye".to_slice, end_stream: true)
        connection.stream_state(1).should eq H2::StreamState::Closed
        stream_id_used_last(connection).should be_nil
        expect_refused(connection, 1, 1)
        # Stream 3 reuses stream 1's object.
        peer.request(3, end_stream: false)
        stream_id_used_last(connection).should eq 3
        connection.send_headers(3, C.response)
        peer.frames
        expect_refused(connection, 1, 1)
        directly_sent_frame(connection, 3, Bytes.new(7)).stream_id.should eq 3_u32
        connection.stream_send_window(3).should eq 65_535 - 7
      end

      it_satisfies "H2-API-direct-send-lone-stream", "forgets a stream the peer or the application resets" do
        peer = peer_with_two_open_responses
        connection = peer.connection
        peer.send(H2::RstStreamFrame.new(3_u32, H2::ErrorCode::Cancel))
        stream_id_used_last(connection).should be_nil
        expect_refused(connection, 3, 1)
        directly_sent_frame(connection, 1, Bytes.new(1))
        stream_id_used_last(connection).should eq 1
        connection.reset_stream(1)
        stream_id_used_last(connection).should be_nil
        peer.frames
        expect_refused(connection, 1, 1)
      end

      it_satisfies "H2-API-direct-send-lone-stream", "forgets a stream the server's GOAWAY refuses" do
        client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
        connection = client.connection
        connection.send_headers(1, C.request("/upload", "POST"))
        connection.send_headers(3, C.request("/upload", "POST"))
        client.frames
        stream_id_used_last(connection).should eq 3
        client.send(H2::GoawayFrame.new(1_u32, H2::ErrorCode::NoError))
        connection.stream_state(3).should eq H2::StreamState::Closed
        stream_id_used_last(connection).should be_nil
        client.frames
        expect_refused(connection, 3, 1)
        directly_sent_frame(connection, 1, Bytes.new(4)).stream_id.should eq 1_u32
      end

      it_satisfies "H2-API-direct-send-lone-stream", "forgets a closed stream whose object a malformed request takes and never opens" do
        peer = Peer.new
        connection = peer.connection
        peer.request(1, end_stream: false)
        connection.send_headers(1, C.response, end_stream: true)
        peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
        stream_id_used_last(connection).should be_nil
        # No :path: stream 3 takes the spare object, then is reset unopened.
        malformed = [C.header(":method", "GET"), C.header(":scheme", "https"), C.header(":authority", "example.com")]
        peer.request(3, malformed, end_stream: false)
        connection.stream_state(3).should eq H2::StreamState::Closed
        stream_id_used_last(connection).should be_nil
        peer.frames
        expect_refused(connection, 3, 1)
      end
    end
  end
end
