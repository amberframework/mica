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

# Serves the second half of *list_of_requests*, one request per read, after
# the first half warmed up, and returns the bytes allocated meanwhile.
private def bytes_allocated_serving(peer : Peer, list_of_requests : Array(Bytes)) : UInt64
  response = C.response
  connection = peer.connection
  half = list_of_requests.size // 2
  serve = ->(range : Range(Int32, Int32)) do
    range.each do |index|
      connection.receive_data(list_of_requests[index]) { }
      connection.send_headers(1 + index * 2, response, end_stream: true)
      connection.data_to_send { }
    end
  end
  serve.call(0...half)
  before = GC.stats.total_bytes
  serve.call(half...list_of_requests.size)
  GC.stats.total_bytes - before
end

# Returns each instance variable of *stream* by name, as text.
private def field_values(stream : T) : Hash(String, String) forall T
  values = {} of String => String
  {% for ivar in T.instance_vars %}
    values[{{ ivar.name.stringify }}] = stream.@{{ ivar.name }}.inspect
  {% end %}
  values
end

describe "Mica::HTTP2::Connection serving one stream at a time" do
  it_satisfies({"H2-API-lone-stream", "H2-API-lent-data"}, "lends each DataReceived's bytes from the read buffer, which a receiver copies to keep past the next read into it") do
    peer = Peer.new
    peer.frames
    peer.request(1, C.request("/upload", "POST"), end_stream: false)
    # The socket's read buffer, filled with one frame and then the next.
    first = C.bytes(H2::DataFrame.new(1_u32, "hello".to_slice))
    second = C.bytes(H2::DataFrame.new(1_u32, "world".to_slice, end_stream: true))
    buffer = Bytes.new(Math.max(first.size, second.size))
    list_of_kept = [] of Bytes
    list_of_lent = [] of Bool
    {first, second}.each do |frame|
      buffer.copy_from(frame)
      peer.connection.receive_data(buffer[0, frame.size]) do |event|
        if event.is_a?(H2::DataReceived)
          data = event.data
          list_of_lent << (buffer.to_unsafe <= data.to_unsafe && data.to_unsafe + data.size <= buffer.to_unsafe + buffer.size)
          list_of_kept << data.dup
        end
      end
    end
    list_of_lent.should eq [true, true]
    list_of_kept.map { |data| String.new(data) }.should eq ["hello", "world"]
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
    # A window of 100 bytes: the core sends WINDOW_UPDATE once 50 are
    # acknowledged.
    peer = Peer.new(limits: H2::ConnectionLimits.custom(initial_window_size: 100))
    peer.frames
    # Stream 1 declares content-length 30, has 20 bytes acknowledged (the
    # credit still pending, under 50) and 10 left unacknowledged, and ends.
    peer.request(1, C.request("/upload", "POST") + [C.header("content-length", "30")], end_stream: false)
    peer.send(H2::DataFrame.new(1_u32, Bytes.new(20)))
    peer.connection.acknowledge_received_data(1, 20)
    peer.send(H2::DataFrame.new(1_u32, Bytes.new(10), end_stream: true))
    peer.connection.send_headers(1, C.response, end_stream: true)
    peer.frames.any?(H2::WindowUpdateFrame).should be_false
    # Stream 3 reuses stream 1's object. It declares content-length 45 and
    # gets the whole window.
    peer.request(3, C.request("/upload", "POST") + [C.header("content-length", "45")], end_stream: false)
    peer.connection.stream_receive_window(3).should eq 100
    events = peer.send(H2::DataFrame.new(3_u32, Bytes.new(45)))
    events.any?(H2::StreamReset).should be_false
    events.select(H2::DataReceived).map(&.data.size).should eq [45]
    peer.connection.stream_receive_window(3).should eq 55
    # Only the 45 bytes stream 3 received are credited, under the 50 that
    # sends WINDOW_UPDATE; stream 1's unacknowledged or pending bytes would
    # push it over.
    peer.connection.acknowledge_received_data(3, 50)
    peer.frames.select(H2::WindowUpdateFrame).map(&.stream_id).should_not contain 3_u32
    peer.connection.stream_receive_window(3).should eq 55
    # 45 bytes match the declared length, so the body ends cleanly.
    ended = peer.send(H2::DataFrame.new(3_u32, Bytes.empty, end_stream: true))
    ended.any?(H2::StreamReset).should be_false
    ended.any?(H2::StreamEnded).should be_true
    peer.connection.stream_state(3).should eq H2::StreamState::HalfClosedRemote
  end

  it_satisfies "H2-API-lone-stream", "allocates under 360 bytes per request when it serves one request per read" do
    peer = Peer.new
    peer.frames
    list_of_requests = Array(Bytes).new(2_000) do |index|
      C.bytes(peer.headers(1 + index * 2, C.request("/items", "POST") + [C.header("content-length", "0")]))
    end
    (bytes_allocated_serving(peer, list_of_requests) / 1_000).should be < 360
  end

  it_satisfies "H2-API-header-list-reuse", "decodes each request into the header list the application gave back, and allocates under 128 bytes per request for literals a client repeats" do
    peer = Peer.new
    peer.frames
    connection = peer.connection
    response = C.response
    # As h2load sends a POST: :method POST, :scheme https and :authority
    # indexed, :path and content-length as literals without indexing.
    block = IO::Memory.new
    block.write(Bytes[0x83, 0x87])
    block.write_byte(0x04_u8)
    block.write_byte(6_u8)
    block << "/items"
    block.write_byte(0x01_u8)
    block.write_byte(11_u8)
    block << "example.com"
    block.write_byte(0x0f_u8)
    block.write_byte(13_u8) # content-length: 28 = 15 + 13
    block.write_byte(1_u8)
    block << "0"
    list_of_requests = Array(Bytes).new(2_000) do |index|
      C.bytes(H2::HeadersFrame.new((1 + index * 2).to_u32, block.to_slice, end_stream: true, end_headers: true))
    end
    list_of_lists = [] of Array(Mica::HPACK::Header)
    serve = ->(range : Range(Int32, Int32)) do
      range.each do |index|
        list_of_headers = nil
        connection.receive_data(list_of_requests[index]) do |event|
          list_of_headers = event.headers if event.is_a?(H2::RequestReceived)
        end
        list = list_of_headers || raise "no request"
        list_of_lists << list if index < 2
        list.map(&.name).should eq [":method", ":scheme", ":path", ":authority", "content-length"] if index < 2
        list[2].value.should eq "/items"
        connection.send_headers(1 + index * 2, response, end_stream: true)
        connection.data_to_send { }
        connection.give_back_header_list(list)
      end
    end
    serve.call(0...1_000)
    list_of_lists[0].same?(list_of_lists[1]).should be_true
    before = GC.stats.total_bytes
    serve.call(1_000...2_000)
    ((GC.stats.total_bytes - before) / 1_000).should be < 128
    # A list grown past RETAINED_HEADER_COUNT is let go.
    large = Array(Mica::HPACK::Header).new(H2::Connection::RETAINED_HEADER_COUNT + 1)
    connection.give_back_header_list(large)
    connection.@spare_header_list.same?(large).should be_false
  end

  it_satisfies "H2-API-lone-stream", "decodes a large header block from the parser's buffer without copying the block" do
    peer = Peer.new
    peer.frames
    large_value = "a" * 4_000
    large = Mica::HPACK::Header.new("x-large", large_value, never_indexed: true)
    list_of_requests = Array(Bytes).new(2_000) do |index|
      C.bytes(peer.headers(1 + index * 2, C.request("/items", "POST") + [C.header("content-length", "0"), large]))
    end
    # The decoded value is the one copy a field needs; copying the 4 KB
    # block before decoding it would add about as much again.
    (bytes_allocated_serving(peer, list_of_requests) / 1_000).should be < large_value.bytesize + 1_500
  end
end

describe Mica::HTTP2::Stream do
  it_satisfies "H2-API-lone-stream", "reopens with every field as .new leaves it" do
    used = H2::Stream.new(1, H2::StreamState::HalfClosedRemote, 10_i64, 20_i64)
    used.state = H2::StreamState::Closed
    used.unacknowledged_bytes = 5_i64
    used.pending_credit = 6_i64
    used.expected_content_length = 7_i64
    used.received_content_bytes = 8_i64
    used.final_headers_received = true
    used.final_headers_sent = true
    used.content_length_unchecked = true
    used.request_method = "HEAD"
    used.sent_content_length = 9_u64
    used.sent_content_bytes = 4_u64
    used.reopen(3, H2::StreamState::Open, 30_i64, 40_i64)
    fresh = H2::Stream.new(3, H2::StreamState::Open, 30_i64, 40_i64)
    # Every instance variable, so a field added to Stream without a reset
    # in #reopen, or without a line above, fails here.
    field_values(used).keys.sort.should eq %w[id state send_window receive_window unacknowledged_bytes pending_credit
      expected_content_length received_content_bytes final_headers_received final_headers_sent
      content_length_unchecked request_method sent_content_length sent_content_bytes].sort
    field_values(used).should eq field_values(fresh)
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
