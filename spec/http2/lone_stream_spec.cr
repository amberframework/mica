require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Serves one request on *stream_id* and ends its response, so the stream
# closes with END_STREAM both ways.
private def serve_one(peer : Peer, stream_id : Int32) : Nil
  peer.request(stream_id)
  peer.connection.send_headers(stream_id, C.response, end_stream: true)
  peer.frames
end

# Returns the error code of the GOAWAY among *list_of_frames*, or nil.
private def goaway_code(list_of_frames : Array(H2::Frame)) : H2::ErrorCode?
  list_of_frames.each do |frame|
    return frame.error_code if frame.is_a?(H2::GoawayFrame)
  end
  nil
end

describe "Mica::HTTP2::Connection serving one stream at a time" do
  it_satisfies "H2-API-lone-stream", "gives each DataReceived its own bytes, which later reads into the same buffer leave unchanged" do
    peer = Peer.new
    peer.frames
    peer.request(1, C.request("/upload", "POST"), end_stream: false)
    # The socket's read buffer, filled with one frame and then the next.
    first = C.bytes(H2::DataFrame.new(1_u32, "hello".to_slice))
    second = C.bytes(H2::DataFrame.new(1_u32, "world".to_slice, end_stream: true))
    buffer = Bytes.new(Math.max(first.size, second.size))
    list_of_data = [] of Bytes
    buffer.copy_from(first)
    peer.connection.receive_data(buffer[0, first.size]) do |event|
      list_of_data << event.data if event.is_a?(H2::DataReceived)
    end
    buffer.copy_from(second)
    peer.connection.receive_data(buffer[0, second.size]) do |event|
      list_of_data << event.data if event.is_a?(H2::DataReceived)
    end
    list_of_data.map { |data| String.new(data) }.should eq ["hello", "world"]
  end

  it_satisfies "H2-API-lone-stream", "remembers how the last CLOSED_STREAMS_KEPT streams closed and forgets older ones" do
    kept = H2::Connection::CLOSED_STREAMS_KEPT
    peer = Peer.new
    peer.frames
    (kept + 1).times { |index| serve_one(peer, 1 + index * 2) }
    # Stream 3 is the oldest still remembered: HEADERS on it, closed with
    # END_STREAM both ways, is a STREAM_CLOSED connection error.
    remembered = Peer.new
    remembered.frames
    (kept + 1).times { |index| serve_one(remembered, 1 + index * 2) }
    remembered.request(3)
    goaway_code(remembered.frames).should eq H2::ErrorCode::StreamClosed
    # Stream 1 was forgotten: HEADERS on it is only an id below one
    # already opened, a PROTOCOL_ERROR connection error.
    peer.request(1)
    goaway_code(peer.frames).should eq H2::ErrorCode::ProtocolError
  end

  it_satisfies "H2-API-lone-stream", "starts each stream with fresh state after the one before it closed" do
    peer = Peer.new
    peer.frames
    # Stream 1 declares a content-length, takes body bytes against its
    # window and ends.
    peer.request(1, C.request("/upload", "POST") + [C.header("content-length", "5")], end_stream: false)
    peer.send(H2::DataFrame.new(1_u32, "hello".to_slice, end_stream: true))
    peer.connection.send_headers(1, C.response, end_stream: true)
    peer.frames
    # Stream 3 declares none: a 7-byte body is valid, and its window is
    # the whole initial window.
    peer.request(3, C.request("/upload", "POST"), end_stream: false)
    peer.connection.stream_receive_window(3).should eq H2::DEFAULT_WINDOW_SIZE
    events = peer.send(H2::DataFrame.new(3_u32, "goodbye".to_slice, end_stream: true))
    events.any?(H2::StreamReset).should be_false
    events.select(H2::DataReceived).map(&.data).should eq ["goodbye".to_slice]
    peer.connection.stream_state(3).should eq H2::StreamState::HalfClosedRemote
  end

  it_satisfies "H2-API-lone-stream", "allocates under 450 bytes per request when it serves one request per read" do
    peer = Peer.new
    peer.frames
    list_of_requests = Array(Bytes).new(2_000) do |index|
      C.bytes(peer.headers(1 + index * 2, C.request("/items", "POST") + [C.header("content-length", "0")]))
    end
    response = C.response
    connection = peer.connection
    serve = ->(range : Range(Int32, Int32)) do
      range.each do |index|
        connection.receive_data(list_of_requests[index]) { }
        connection.send_headers(1 + index * 2, response, end_stream: true)
        connection.data_to_send { }
      end
    end
    serve.call(0...1_000)
    before = GC.stats.total_bytes
    serve.call(1_000...2_000)
    ((GC.stats.total_bytes - before) / 1_000).should be < 450
  end
end

describe Mica::HTTP2::FrameParser do
  it_satisfies "H2-API-lone-stream", "lends a HEADERS field block from its buffer only when asked, valid until the next feed" do
    peer = Peer.new
    first = C.bytes(H2::HeadersFrame.new(1_u32, Bytes[1, 2, 3, 4], end_stream: true))
    second = C.bytes(H2::HeadersFrame.new(3_u32, Bytes[9, 9, 9, 9], end_stream: true))
    {true, false}.each do |lends|
      parser = H2::FrameParser.new(limits: C::PEER_FRAME_LIMITS, expect_preface: false, lends_field_blocks: lends)
      parser.feed(first)
      frame = parser.next_frame.as(H2::HeadersFrame)
      frame.field_block.should eq Bytes[1, 2, 3, 4]
      parser.feed(second)
      parser.next_frame.as(H2::HeadersFrame).field_block.should eq Bytes[9, 9, 9, 9]
      frame.field_block.should eq(lends ? Bytes[9, 9, 9, 9] : Bytes[1, 2, 3, 4])
    end
  end
end

describe Mica::HTTP2::FieldRules do
  it_satisfies "H2-API-lone-stream", "checks a well-formed request with a content-length without allocating" do
    list_of_headers = C.request("/items", "POST") + [C.header("content-length", "1234"), C.header("host", "Example.com")]
    Mica::HTTP2::FieldRules.check_request(list_of_headers)
    before = GC.stats.total_bytes
    100.times do
      Mica::HTTP2::FieldRules.check_request(list_of_headers).content_length.should eq 1234
    end
    (GC.stats.total_bytes - before).should eq 0
  end

  it_satisfies "H2-API-lone-stream", "parses content-length lists in place as the split form did" do
    rules = Mica::HTTP2::FieldRules
    rules.merge_content_length(nil, "42").should eq 42
    rules.merge_content_length(nil, " 42 , 42").should eq 42
    rules.merge_content_length(nil, "42,43").should be_nil
    rules.merge_content_length(nil, "").should be_nil
    rules.merge_content_length(nil, "42,").should be_nil
    rules.merge_content_length(nil, ",42").should be_nil
    rules.merge_content_length(nil, "4 2").should be_nil
    rules.merge_content_length(nil, "-1").should be_nil
    rules.merge_content_length(nil, "1234567890123456789").should be_nil
    rules.merge_content_length(nil, "123456789012345678").should eq 123456789012345678
    rules.merge_content_length(7_i64, "7").should eq 7
    rules.merge_content_length(7_i64, "8").should be_nil
  end
end
