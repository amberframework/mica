require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Every case of h2spec v2.6.0's "http2" and "hpack" groups
# (spec/requirements/h2spec.tsv), replayed against the connection core:
# the same frames, and the answer h2spec accepts (the RFC's error code, as
# a stream or a connection error). Where h2spec waits for the server's
# response, the application here answers at once.

private def raw(type : Int32, flags : Int32, stream_id : Int, payload : Bytes = Bytes.empty, length : Int32 = payload.size) : Bytes
  HTTP2Spec.raw(type, flags, stream_id.to_u32, payload, length)
end

private def data(stream_id : Int, text : String, end_stream : Bool = true) : H2::DataFrame
  H2::DataFrame.new(stream_id.to_u32, text.to_slice, end_stream: end_stream)
end

# Opens stream 1 with a request that ends with its headers, lets the
# application answer it completely, and returns the peer.
private def closed_by_end_stream : Peer
  peer = Peer.new
  peer.request(1)
  peer.connection.send_headers(1, C.response, end_stream: true)
  peer.frames
  peer
end

private def request_answer(list : Array(Mica::HPACK::Header), end_stream : Bool = true) : String
  peer = Peer.new
  C.answer(peer, peer.headers(1, list, end_stream: end_stream))
end

private def common_with(*pairs : {String, String}) : Array(Mica::HPACK::Header)
  C.request + pairs.to_a.map { |pair| C.header(pair[0], pair[1]) }
end

# Sends the common request's block followed by *representation* and
# returns the answer.
private def hpack_answer(representation : Bytes) : String
  peer = Peer.new
  io = IO::Memory.new
  io.write(peer.block(C.request))
  io.write(representation)
  C.answer(peer, H2::HeadersFrame.new(1_u32, io.to_slice, end_stream: true))
end

describe "h2spec v2.6.0 connection-level cases" do
  describe "http2/3.5 HTTP/2 connection preface" do
    it_satisfies "H2SPEC-http2-3.5-1", "sends SETTINGS as the server's first frame" do
      connection = H2::Connection.new(H2::Role::Server, H2::ConnectionLimits::PUBLIC_SERVER)
      C.frames_of(connection.data_to_send).first.should be_a(H2::SettingsFrame)
    end

    it_satisfies "H2SPEC-http2-3.5-2", "ends the connection on an invalid preface" do
      peer = Peer.new(handshake: false)
      peer.connection.data_to_send
      C.answer_bytes(peer, "INVALID CONNECTION PREFACE\r\n\r\n".to_slice).should eq "connection ProtocolError"
    end
  end

  describe "http2/4.1 Frame format" do
    it_satisfies "H2SPEC-http2-4.1-1", "ignores a frame of unknown type" do
      peer = Peer.new
      peer.send_bytes(raw(0x16, 0, 0, Bytes.new(8)))
      peer.send(H2::PingFrame.new(7_u64))
      peer.frames.should eq [H2::PingFrame.new(7_u64, ack: true)] of H2::Frame
    end

    it_satisfies "H2SPEC-http2-4.1-2", "ignores undefined flags" do
      peer = Peer.new
      peer.send_bytes(raw(0x6, 0x16, 0, Bytes.new(8)))
      peer.frames.should eq [H2::PingFrame.new(0_u64, ack: true)] of H2::Frame
    end

    it_satisfies "H2SPEC-http2-4.1-3", "ignores the reserved bit" do
      peer = Peer.new
      peer.send_bytes(raw(0x6, 0, 0x8000_0000_u32, Bytes.new(8)))
      peer.frames.should eq [H2::PingFrame.new(0_u64, ack: true)] of H2::Frame
    end
  end

  describe "http2/4.2 Frame size" do
    it_satisfies "H2SPEC-http2-4.2-1", "takes a DATA frame of 2^14 octets" do
      peer = Peer.new
      peer.request(1, C.request("/", "POST"), end_stream: false)
      events = peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384), end_stream: true))
      C.names(events).should eq ["DataReceived", "StreamEnded"]
      peer.connection.send_headers(1, C.response, end_stream: true)
      peer.frames.first.should be_a(H2::HeadersFrame)
    end

    it_satisfies "H2SPEC-http2-4.2-2", "answers DATA over SETTINGS_MAX_FRAME_SIZE with FRAME_SIZE_ERROR" do
      peer = Peer.new
      peer.request(1, C.request("/", "POST"), end_stream: false)
      C.answer_bytes(peer, raw(0x0, 0x1, 1, Bytes.new(16_385))).should eq "connection FrameSizeError"
    end

    it_satisfies "H2SPEC-http2-4.2-3", "answers HEADERS over SETTINGS_MAX_FRAME_SIZE with a FRAME_SIZE_ERROR connection error" do
      peer = Peer.new
      block = peer.block(common_with({"x-dummy", "x" * 16_384}))
      C.answer_bytes(peer, raw(0x1, 0x5, 1, block)).should eq "connection FrameSizeError"
    end
  end

  describe "http2/4.3 Header compression and decompression" do
    it_satisfies "H2SPEC-http2-4.3-1", "answers an invalid header block fragment with COMPRESSION_ERROR" do
      C.answer_bytes(Peer.new, raw(0x1, 0x5, 1, Bytes[0x40])).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-http2-4.3-2", "answers PRIORITY inside a header block with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1, end_headers: false), H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)))
        .should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-4.3-3", "answers HEADERS on another stream inside a header block with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1, end_headers: false), peer.headers(3)).should eq "connection ProtocolError"
    end
  end

  describe "http2/5.1 Stream states" do
    it_satisfies "H2SPEC-http2-5.1-1", "idle: answers DATA with PROTOCOL_ERROR" do
      C.answer(Peer.new, data(1, "test")).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-2", "idle: answers RST_STREAM with PROTOCOL_ERROR" do
      C.answer(Peer.new, H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-3", "idle: answers WINDOW_UPDATE with PROTOCOL_ERROR" do
      C.answer(Peer.new, H2::WindowUpdateFrame.new(1_u32, 100_u32)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-4", "idle: answers CONTINUATION with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, H2::ContinuationFrame.new(1_u32, peer.block(C.request))).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-5", "half closed (remote): answers DATA with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, data(1, "test")).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-6", "half closed (remote): answers HEADERS with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, peer.headers(1)).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-7", "half closed (remote): answers CONTINUATION with STREAM_CLOSED or PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, H2::ContinuationFrame.new(1_u32, peer.block(C.request))).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-8", "closed: answers DATA after the peer's RST_STREAM with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      C.answer(peer, data(1, "test")).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-9", "closed: answers HEADERS after the peer's RST_STREAM with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      C.answer(peer, peer.headers(1)).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-10", "closed: answers CONTINUATION after the peer's RST_STREAM with STREAM_CLOSED or PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      C.answer(peer, H2::ContinuationFrame.new(1_u32, peer.block(C.request))).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1-11", "closed: answers DATA on a finished stream with STREAM_CLOSED" do
      C.answer(closed_by_end_stream, data(1, "test")).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-12", "closed: answers HEADERS on a finished stream with a STREAM_CLOSED connection error" do
      peer = closed_by_end_stream
      C.answer(peer, peer.headers(1)).should eq "connection StreamClosed"
    end

    it_satisfies "H2SPEC-http2-5.1-13", "closed: answers CONTINUATION on a finished stream with STREAM_CLOSED or PROTOCOL_ERROR" do
      peer = closed_by_end_stream
      C.answer(peer, H2::ContinuationFrame.new(1_u32, peer.block(C.request))).should eq "connection ProtocolError"
    end
  end

  describe "http2/5.1.1 Stream identifiers" do
    it_satisfies "H2SPEC-http2-5.1.1-1", "answers an even stream id with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(2)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-5.1.1-2", "answers a stream id below an earlier one with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(5)
      C.answer(peer, peer.headers(3)).should eq "connection ProtocolError"
    end
  end

  describe "http2/5.1.2 Stream concurrency" do
    it_satisfies "H2SPEC-http2-5.1.2-1", "answers a stream over SETTINGS_MAX_CONCURRENT_STREAMS with REFUSED_STREAM" do
      peer = Peer.new
      100.times { |index| peer.request(1 + 2 * index, end_stream: false) }
      C.answer(peer, peer.headers(201)).should eq "stream 201 RefusedStream"
    end
  end

  describe "http2/5.3.1 Stream dependencies" do
    it_satisfies "H2SPEC-http2-5.3.1-1", "answers HEADERS that depends on its own stream with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1, priority: H2::Priority.new(1_u32, 255_u8))).should eq "stream 1 ProtocolError"
      # The block was still decoded: the next request works.
      C.names(peer.request(3)).should eq ["RequestReceived", "StreamEnded"]
    end

    it_satisfies "H2SPEC-http2-5.3.1-2", "answers PRIORITY that depends on its own stream with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x2, 0, 1, Bytes[0, 0, 0, 1, 255])).should eq "connection ProtocolError"
      peer = Peer.new
      peer.request(1)
      C.answer_bytes(peer, raw(0x2, 0, 1, Bytes[0, 0, 0, 1, 255])).should eq "stream 1 ProtocolError"
    end
  end

  describe "http2/5.4.1 Connection error handling" do
    it_satisfies "H2SPEC-http2-5.4.1-1", "ends the connection on an invalid PING" do
      peer = Peer.new
      peer.send_bytes(raw(0x6, 0, 3, Bytes.new(8)))
      peer.connection.closed?.should be_true
    end

    it_satisfies "H2SPEC-http2-5.4.1-2", "sends GOAWAY first on a connection error" do
      peer = Peer.new
      peer.send_bytes(raw(0x6, 0, 3, Bytes.new(8)))
      list_of_frames = peer.frames
      list_of_frames.size.should eq 1
      C.goaway_code(list_of_frames).should eq H2::ErrorCode::ProtocolError
    end
  end

  describe "http2/5.5 Extending HTTP/2" do
    it_satisfies "H2SPEC-http2-5.5-1", "ignores an unknown extension frame" do
      peer = Peer.new
      peer.send_bytes(raw(0x16, 0, 0, Bytes.new(8)))
      peer.send(H2::PingFrame.new(0_u64))
      peer.frames.should eq [H2::PingFrame.new(0_u64, ack: true)] of H2::Frame
    end

    it_satisfies "H2SPEC-http2-5.5-2", "answers an unknown extension frame inside a header block with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.send(peer.headers(1, end_headers: false))
      C.answer_bytes(peer, raw(0x16, 0, 0, Bytes.new(8))).should eq "connection ProtocolError"
    end
  end

  describe "http2/6.1 DATA" do
    it_satisfies "H2SPEC-http2-6.1-1", "answers DATA on stream 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x0, 0x1, 0, "test".to_slice)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.1-2", "answers DATA on a stream that is not open or half-closed (local) with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, data(1, "test")).should eq "stream 1 StreamClosed"
    end

    it_satisfies "H2SPEC-http2-6.1-3", "answers DATA with an invalid pad length with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer_bytes(peer, raw(0x0, 0x9, 1, Bytes[0x06, 0x54, 0x65, 0x73, 0x74])).should eq "connection ProtocolError"
    end
  end

  describe "http2/6.2 HEADERS" do
    it_satisfies "H2SPEC-http2-6.2-1", "answers PRIORITY after HEADERS without END_HEADERS with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1, end_headers: false), H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)))
        .should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.2-2", "answers HEADERS on another stream inside a header block with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1, end_headers: false), peer.headers(3)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.2-3", "answers HEADERS on stream 0 with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer_bytes(peer, raw(0x1, 0x5, 0, peer.block(C.request))).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.2-4", "answers HEADERS with an invalid pad length with PROTOCOL_ERROR" do
      peer = Peer.new
      block = peer.block(C.request)
      payload = Bytes.new(block.size + 1)
      payload[0] = (block.size + 2).to_u8
      payload[1, block.size].copy_from(block)
      C.answer_bytes(peer, raw(0x1, 0x0d, 1, payload)).should eq "connection ProtocolError"
    end
  end

  describe "http2/6.3 PRIORITY" do
    it_satisfies "H2SPEC-http2-6.3-1", "answers PRIORITY on stream 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x2, 0, 0, Bytes[0x80, 0, 0, 1, 255])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.3-2", "answers PRIORITY of other than 5 octets with FRAME_SIZE_ERROR" do
      peer = Peer.new
      peer.request(1)
      C.answer_bytes(peer, raw(0x2, 0, 1, Bytes[0x80, 0, 0, 1])).should eq "stream 1 FrameSizeError"
    end
  end

  describe "http2/6.4 RST_STREAM" do
    it_satisfies "H2SPEC-http2-6.4-1", "answers RST_STREAM on stream 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x3, 0, 0, Bytes[0, 0, 0, 8])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.4-2", "answers RST_STREAM on an idle stream with PROTOCOL_ERROR" do
      C.answer(Peer.new, H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel)).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.4-3", "answers RST_STREAM of other than 4 octets with FRAME_SIZE_ERROR" do
      peer = Peer.new
      peer.request(1)
      C.answer_bytes(peer, raw(0x3, 0, 1, Bytes[0, 0, 0])).should eq "connection FrameSizeError"
    end
  end

  describe "http2/6.5 SETTINGS" do
    it_satisfies "H2SPEC-http2-6.5-1", "answers a SETTINGS acknowledgment with a payload with FRAME_SIZE_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0x1, 0, Bytes[0, 4, 0, 0, 0, 1])).should eq "connection FrameSizeError"
    end

    it_satisfies "H2SPEC-http2-6.5-2", "answers SETTINGS on a stream other than 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 1, Bytes[0, 4, 0, 0, 0, 1])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.5-3", "answers SETTINGS of a length other than a multiple of 6 with FRAME_SIZE_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 3, 0, 0, 0])).should eq "connection FrameSizeError"
    end
  end

  describe "http2/6.5.2 Defined SETTINGS parameters" do
    it_satisfies "H2SPEC-http2-6.5.2-1", "answers SETTINGS_ENABLE_PUSH other than 0 or 1 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 2, 0, 0, 0, 2])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.5.2-2", "answers SETTINGS_INITIAL_WINDOW_SIZE over 2^31-1 with FLOW_CONTROL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 4, 0x80, 0, 0, 0])).should eq "connection FlowControlError"
    end

    it_satisfies "H2SPEC-http2-6.5.2-3", "answers SETTINGS_MAX_FRAME_SIZE below 16,384 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 5, 0, 0, 0x3f, 0xff])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.5.2-4", "answers SETTINGS_MAX_FRAME_SIZE over 16,777,215 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 5, 0x01, 0, 0, 0])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.5.2-5", "ignores an unknown SETTINGS identifier" do
      peer = Peer.new
      peer.send_bytes(raw(0x4, 0, 0, Bytes[0, 0xff, 0, 0, 0, 1]))
      peer.send(H2::PingFrame.new(3_u64))
      peer.frames.should eq [H2::SettingsFrame.new(ack: true), H2::PingFrame.new(3_u64, ack: true)] of H2::Frame
    end
  end

  describe "http2/6.5.3 Settings synchronization" do
    it_satisfies "H2SPEC-http2-6.5.3-1", "applies repeated SETTINGS_INITIAL_WINDOW_SIZE values in order" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 100_u32),
                                       H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
      peer.frames.should eq [H2::SettingsFrame.new(ack: true)] of H2::Frame
      peer.request(1)
      peer.connection.send_headers(1, C.response)
      peer.connection.send_data(1, "test".to_slice, end_stream: true).should eq 1
    end

    it_satisfies "H2SPEC-http2-6.5.3-2", "acknowledges SETTINGS at once" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new)
      peer.frames.should eq [H2::SettingsFrame.new(ack: true)] of H2::Frame
    end
  end

  describe "http2/6.7 PING" do
    it_satisfies "H2SPEC-http2-6.7-1", "answers PING with an acknowledgment carrying the same data" do
      peer = Peer.new
      peer.send(H2::PingFrame.new(IO::ByteFormat::BigEndian.decode(UInt64, "h2spec\0\0".to_slice)))
      peer.frames.first.as(H2::PingFrame).opaque_data.should eq IO::ByteFormat::BigEndian.decode(UInt64, "h2spec\0\0".to_slice)
    end

    it_satisfies "H2SPEC-http2-6.7-2", "does not answer a PING acknowledgment" do
      peer = Peer.new
      peer.send(H2::PingFrame.new(1_u64, ack: true), H2::PingFrame.new(2_u64))
      peer.frames.should eq [H2::PingFrame.new(2_u64, ack: true)] of H2::Frame
    end

    it_satisfies "H2SPEC-http2-6.7-3", "answers PING on a stream other than 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x6, 0, 1, Bytes.new(8))).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.7-4", "answers PING of other than 8 octets with FRAME_SIZE_ERROR" do
      C.answer_bytes(Peer.new, raw(0x6, 0, 0, Bytes.new(6))).should eq "connection FrameSizeError"
    end
  end

  describe "http2/6.8 GOAWAY" do
    it_satisfies "H2SPEC-http2-6.8-1", "answers GOAWAY on a stream other than 0 with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x7, 0, 1, Bytes.new(8))).should eq "connection ProtocolError"
    end
  end

  describe "http2/6.9 WINDOW_UPDATE" do
    it_satisfies "H2SPEC-http2-6.9-1", "answers a zero increment on the connection with PROTOCOL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x8, 0, 0, Bytes[0, 0, 0, 0])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.9-2", "answers a zero increment on a stream with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer_bytes(peer, raw(0x8, 0, 1, Bytes[0, 0, 0, 0])).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.9-3", "answers WINDOW_UPDATE of other than 4 octets with FRAME_SIZE_ERROR" do
      C.answer_bytes(Peer.new, raw(0x8, 0, 0, Bytes[0, 0, 1])).should eq "connection FrameSizeError"
    end
  end

  describe "http2/6.9.1 The flow-control window" do
    it_satisfies "H2SPEC-http2-6.9.1-1", "sends no more DATA than an initial window of 1 allows" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
      peer.request(1)
      peer.connection.send_headers(1, C.response)
      peer.connection.send_data(1, "body".to_slice, end_stream: true)
      list_of_frames = peer.frames.select(H2::DataFrame)
      list_of_frames.map(&.payload_size).should eq [1]
    end

    it_satisfies "H2SPEC-http2-6.9.1-2", "answers a connection window over 2^31-1 with FLOW_CONTROL_ERROR" do
      peer = Peer.new
      peer.send(H2::WindowUpdateFrame.new(0_u32, H2::MAX_WINDOW_SIZE // 2))
      C.answer(peer, H2::WindowUpdateFrame.new(0_u32, H2::MAX_WINDOW_SIZE // 2 + 1)).should eq "connection FlowControlError"
    end

    it_satisfies "H2SPEC-http2-6.9.1-3", "answers a stream window over 2^31-1 with a FLOW_CONTROL_ERROR RST_STREAM" do
      peer = Peer.new
      peer.request(1)
      peer.send(H2::WindowUpdateFrame.new(1_u32, H2::MAX_WINDOW_SIZE // 2))
      C.answer(peer, H2::WindowUpdateFrame.new(1_u32, H2::MAX_WINDOW_SIZE // 2 + 1)).should eq "stream 1 FlowControlError"
    end
  end

  describe "http2/6.9.2 Initial flow-control window size" do
    it_satisfies "H2SPEC-http2-6.9.2-1", "adjusts open streams when SETTINGS_INITIAL_WINDOW_SIZE changes after HEADERS" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 0_u32)]))
      peer.request(1)
      peer.connection.send_headers(1, C.response)
      peer.connection.send_data(1, "test".to_slice, end_stream: true).should eq 0
      events = peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
      C.of_type(events, H2::WindowUpdated).first.stream_id.should eq 1
      peer.connection.send_data(1, "test".to_slice, end_stream: true).should eq 1
      peer.frames.select(H2::DataFrame).map(&.payload_size).should eq [1]
    end

    it_satisfies "H2SPEC-http2-6.9.2-2", "tracks a negative stream window" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 3_u32)]))
      peer.request(1)
      peer.connection.send_headers(1, C.response)
      peer.connection.send_data(1, "hello".to_slice).should eq 3
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 2_u32)]))
      peer.send(H2::WindowUpdateFrame.new(1_u32, 2_u32))
      peer.frames
      peer.connection.send_data(1, "lo".to_slice).should eq 1
      peer.frames.select(H2::DataFrame).map(&.payload_size).should eq [1]
    end

    it_satisfies "H2SPEC-http2-6.9.2-3", "answers SETTINGS_INITIAL_WINDOW_SIZE over 2^31-1 with FLOW_CONTROL_ERROR" do
      C.answer_bytes(Peer.new, raw(0x4, 0, 0, Bytes[0, 4, 0x80, 0, 0, 0])).should eq "connection FlowControlError"
    end
  end

  describe "http2/6.10 CONTINUATION" do
    it_satisfies "H2SPEC-http2-6.10-1", "takes several CONTINUATION frames after HEADERS" do
      peer = Peer.new
      block = peer.block(common_with({"x-dummy1", "x" * 100}, {"x-dummy2", "x" * 100}))
      events = peer.send(H2::HeadersFrame.new(1_u32, block[0, 50], end_stream: true, end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[50, 100], end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[150, block.size - 150]))
      C.names(events).should eq ["RequestReceived", "StreamEnded"]
    end

    it_satisfies "H2SPEC-http2-6.10-2", "answers another frame after CONTINUATION without END_HEADERS with PROTOCOL_ERROR" do
      peer = Peer.new
      block = peer.block(C.request)
      C.answer(peer, H2::HeadersFrame.new(1_u32, block[0, 2], end_stream: true, end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[2, 2], end_headers: false), data(1, "test"))
        .should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.10-3", "answers CONTINUATION on stream 0 with PROTOCOL_ERROR" do
      peer = Peer.new
      block = peer.block(C.request)
      C.answer(peer, H2::HeadersFrame.new(1_u32, block[0, 2], end_stream: true, end_headers: false),
        H2::ContinuationFrame.new(0_u32, block[2, block.size - 2])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.10-4", "answers CONTINUATION after HEADERS with END_HEADERS with PROTOCOL_ERROR" do
      peer = Peer.new
      C.answer(peer, peer.headers(1), H2::ContinuationFrame.new(1_u32, Bytes[0x82])).should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.10-5", "answers CONTINUATION after CONTINUATION with END_HEADERS with PROTOCOL_ERROR" do
      peer = Peer.new
      block = peer.block(C.request)
      C.answer(peer, H2::HeadersFrame.new(1_u32, block[0, 2], end_stream: true, end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[2, block.size - 2]), H2::ContinuationFrame.new(1_u32, Bytes[0x82]))
        .should eq "connection ProtocolError"
    end

    it_satisfies "H2SPEC-http2-6.10-6", "answers CONTINUATION after DATA with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer(peer, data(1, "test"), H2::ContinuationFrame.new(1_u32, Bytes[0x82])).should eq "connection ProtocolError"
    end
  end

  describe "http2/7 Error codes" do
    it_satisfies "H2SPEC-http2-7-1", "triggers nothing special on GOAWAY with an unknown error code" do
      peer = Peer.new
      peer.send(H2::GoawayFrame.new(0_u32, 0xff_u32), H2::PingFrame.new(5_u64))
      peer.frames.should eq [H2::PingFrame.new(5_u64, ack: true)] of H2::Frame
    end

    it_satisfies "H2SPEC-http2-7-2", "triggers nothing special on RST_STREAM with an unknown error code" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      events = peer.send(H2::RstStreamFrame.new(1_u32, 0xff_u32), H2::PingFrame.new(5_u64))
      C.of_type(events, H2::StreamReset).first.error_code_value.should eq 0xff
      peer.frames.should eq [H2::PingFrame.new(5_u64, ack: true)] of H2::Frame
    end
  end

  describe "http2/8.1 HTTP request/response exchange" do
    it_satisfies "H2SPEC-http2-8.1-1", "answers a second HEADERS without END_STREAM with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer(peer, peer.headers(1, [C.header("x-trailer", "1")], end_stream: false)).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2-1", "answers an uppercase field name with PROTOCOL_ERROR" do
      request_answer(common_with({"X-TEST", "ok"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.1-1", "answers an unknown pseudo-header field with PROTOCOL_ERROR" do
      request_answer(common_with({":test", "ok"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.1-2", "answers a response pseudo-header field in a request with PROTOCOL_ERROR" do
      request_answer(common_with({":status", "200"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.1-3", "answers a pseudo-header field in trailers with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(data(1, "test", end_stream: false))
      C.answer(peer, peer.headers(1, [C.header(":method", "POST")], end_stream: true)).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.1-4", "answers a pseudo-header field after a regular one with PROTOCOL_ERROR" do
      request_answer([C.header(":method", "GET"), C.header(":scheme", "https"), C.header("x-test", "ok"),
                      C.header(":path", "/")]).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.2-1", "answers a connection-specific field with PROTOCOL_ERROR" do
      request_answer(common_with({"connection", "keep-alive"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.2-2", "answers TE other than trailers with PROTOCOL_ERROR" do
      request_answer(common_with({"te", "trailers, deflate"})).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-1", "answers an empty :path with PROTOCOL_ERROR" do
      request_answer([C.header(":method", "GET"), C.header(":scheme", "https"), C.header(":path", ""),
                      C.header(":authority", "example.com")]).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-2", "answers a request without :method with PROTOCOL_ERROR" do
      request_answer(C.request.reject { |header| header.name == ":method" }).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-3", "answers a request without :scheme with PROTOCOL_ERROR" do
      request_answer(C.request.reject { |header| header.name == ":scheme" }).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-4", "answers a request without :path with PROTOCOL_ERROR" do
      request_answer(C.request.reject { |header| header.name == ":path" }).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-5", "answers a duplicated :method with PROTOCOL_ERROR" do
      request_answer([C.header(":method", "GET")] + C.request).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-6", "answers a duplicated :scheme with PROTOCOL_ERROR" do
      request_answer([C.header(":scheme", "https")] + C.request).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.3-7", "answers a duplicated :path with PROTOCOL_ERROR" do
      request_answer([C.header(":path", "/")] + C.request).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.6-1", "answers content-length that differs from the DATA bytes with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, common_with({"content-length", "1"}), end_stream: false)
      C.answer(peer, data(1, "test")).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2SPEC-http2-8.1.2.6-2", "answers content-length that differs from the sum of several DATA frames with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, common_with({"content-length", "1"}), end_stream: false)
      C.answer(peer, data(1, "test", end_stream: false), data(1, "test")).should eq "stream 1 ProtocolError"
    end
  end

  describe "http2/8.2 Server push" do
    it_satisfies "H2SPEC-http2-8.2-1", "answers PUSH_PROMISE from a client with PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer(peer, H2::PushPromiseFrame.new(1_u32, 2_u32, peer.block(C.request))).should eq "connection ProtocolError"
    end
  end

  describe "hpack" do
    it_satisfies "H2SPEC-hpack-2.3.3-1", "answers an indexed field with an invalid index with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0xc6]).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-2.3.3-2", "answers a literal field with an invalid name index with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x7f, 0x07, 0x00]).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-4.2-1", "answers a table size update at the end of a block with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x21]).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-5.2-1", "answers Huffman padding longer than 7 bits with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x00, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x84, 0x49, 0x50, 0x9f, 0xff])
        .should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-5.2-2", "answers Huffman padding with zeros with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x00, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x83, 0x49, 0x50, 0x90]).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-5.2-3", "answers a Huffman string holding EOS with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x00, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x87, 0x49, 0x51, 0xff, 0xff, 0xff, 0xfa, 0x7f])
        .should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-6.1-1", "answers index 0 with COMPRESSION_ERROR" do
      hpack_answer(Bytes[0x80]).should eq "connection CompressionError"
    end

    it_satisfies "H2SPEC-hpack-6.3-1", "answers a table size update over SETTINGS_HEADER_TABLE_SIZE with COMPRESSION_ERROR" do
      peer = Peer.new
      # 0x3f 0xe2 0x1f: a size update to 4,097, one over the advertised 4,096.
      io = IO::Memory.new
      io.write(Bytes[0x3f, 0xe2, 0x1f])
      io.write(peer.block(C.request))
      C.answer(peer, H2::HeadersFrame.new(1_u32, io.to_slice, end_stream: true)).should eq "connection CompressionError"
    end
  end
end

# The generic group: behavior every server must accept, each checked by
# the response (or acknowledgment) h2spec waits for.

# Sends *list_of_frames* after the handshake, answers every request with a
# response, and returns the frames the connection sent.
private def served(peer : Peer, *list_of_frames : H2::Frame) : Array(H2::Frame)
  peer.frames
  events = peer.send(*list_of_frames)
  C.of_type(events, H2::RequestReceived).each do |request|
    peer.connection.send_headers(request.stream_id, C.response)
    peer.connection.send_data(request.stream_id, "ok".to_slice, end_stream: true)
  end
  peer.frames
end

private def response_on?(list_of_frames : Array(H2::Frame), stream_id : Int32) : Bool
  list_of_frames.any? { |frame| frame.is_a?(H2::HeadersFrame) && frame.stream_id == stream_id }
end

private def generic_hpack_answer(representation : Bytes, prefix : Bool = false) : Array(H2::Frame)
  peer = Peer.new
  io = IO::Memory.new
  io.write(representation) if prefix
  io.write(peer.block(C.request))
  io.write(representation) unless prefix
  served(peer, H2::HeadersFrame.new(1_u32, io.to_slice, end_stream: true))
end

describe "h2spec v2.6.0 generic cases" do
  it_satisfies "H2SPEC-generic-1-1", "accepts the client preface and sends SETTINGS without ACK first" do
    peer = Peer.new(handshake: false)
    peer.send_bytes(H2::PREFACE)
    peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 65_535_u32)]))
    first = peer.frames.first.as(H2::SettingsFrame)
    first.ack?.should be_false
  end

  it_satisfies "H2SPEC-generic-2-1", "accepts PRIORITY on an idle stream" do
    peer = Peer.new
    served(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)), H2::PingFrame.new(1_u64))
      .should eq [H2::PingFrame.new(1_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-2-2", "accepts WINDOW_UPDATE on a half-closed (remote) stream" do
    peer = Peer.new
    peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
    peer.request(1)
    peer.connection.send_headers(1, C.response)
    peer.connection.send_data(1, "ok".to_slice, end_stream: true).should eq 1
    peer.frames
    peer.send(H2::WindowUpdateFrame.new(1_u32, 1_u32))
    peer.connection.send_data(1, "k".to_slice, end_stream: true).should eq 1
    peer.frames.select(H2::DataFrame).size.should eq 1
  end

  it_satisfies "H2SPEC-generic-2-3", "accepts PRIORITY on a half-closed (remote) stream" do
    peer = Peer.new
    peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
    peer.request(1)
    C.answer(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)), H2::WindowUpdateFrame.new(1_u32, 1_u32))
      .should eq "ok"
    peer.connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote
  end

  it_satisfies "H2SPEC-generic-2-4", "accepts RST_STREAM on a half-closed (remote) stream" do
    peer = Peer.new
    peer.request(1)
    served(peer, H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel), H2::PingFrame.new(2_u64))
      .should eq [H2::PingFrame.new(2_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-2-5", "accepts PRIORITY on a closed stream" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1)), 1).should be_true
    served(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)), H2::PingFrame.new(3_u64))
      .should eq [H2::PingFrame.new(3_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.1-1", "accepts a DATA frame" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "POST"), end_stream: false), data(1, "test")), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.1-2", "accepts several DATA frames" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "POST"), end_stream: false), data(1, "test", false),
      data(1, "test")), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.1-3", "accepts a padded DATA frame" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "POST"), end_stream: false),
      H2::DataFrame.new(1_u32, "test".to_slice, end_stream: true, padding: 5_u8)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.2-1", "accepts a HEADERS frame" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.2-2", "accepts a padded HEADERS frame" do
    peer = Peer.new
    response_on?(served(peer, H2::HeadersFrame.new(1_u32, peer.block(C.request), end_stream: true, padding: 8_u8)), 1)
      .should be_true
  end

  it_satisfies "H2SPEC-generic-3.2-3", "accepts a HEADERS frame with priority" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, priority: H2::Priority.new(0_u32, 255_u8))), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.3-1", "accepts PRIORITY with weight 1" do
    peer = Peer.new
    response_on?(served(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 0_u8)), peer.headers(1)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.3-2", "accepts PRIORITY with weight 256" do
    peer = Peer.new
    response_on?(served(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 255_u8)), peer.headers(1)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.3-3", "accepts PRIORITY with a stream dependency" do
    peer = Peer.new
    response_on?(served(peer, H2::PriorityFrame.new(3_u32, H2::Priority.new(1_u32, 0_u8)), peer.headers(1)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.3-4", "accepts an exclusive PRIORITY" do
    peer = Peer.new
    response_on?(served(peer, H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 0_u8, true)), peer.headers(1)), 1)
      .should be_true
  end

  it_satisfies "H2SPEC-generic-3.3-5", "answers HEADERS on a lower stream id after PRIORITY on an idle one" do
    peer = Peer.new
    response_on?(served(peer, H2::PriorityFrame.new(3_u32, H2::Priority.new(0_u32, 255_u8)), peer.headers(1)), 1)
      .should be_true
  end

  it_satisfies "H2SPEC-generic-3.4-1", "accepts RST_STREAM" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    served(peer, H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel), H2::PingFrame.new(4_u64))
      .should eq [H2::PingFrame.new(4_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.5-1", "accepts SETTINGS with every defined parameter" do
    peer = Peer.new
    served(peer, H2::SettingsFrame.new([
      H2::Setting.new(H2::SettingId::HeaderTableSize, 4_096_u32), H2::Setting.new(H2::SettingId::EnablePush, 1_u32),
      H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 100_u32),
      H2::Setting.new(H2::SettingId::InitialWindowSize, 65_535_u32),
      H2::Setting.new(H2::SettingId::MaxFrameSize, 16_384_u32), H2::Setting.new(H2::SettingId::MaxHeaderListSize, 100_u32),
    ])).should eq [H2::SettingsFrame.new(ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.7-1", "accepts PING" do
    served(Peer.new, H2::PingFrame.new(5_u64)).should eq [H2::PingFrame.new(5_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.8-1", "accepts GOAWAY and still answers PING" do
    served(Peer.new, H2::GoawayFrame.new(0_u32, H2::ErrorCode::NoError, "h2spec".to_slice), H2::PingFrame.new(6_u64))
      .should eq [H2::PingFrame.new(6_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.9-1", "accepts WINDOW_UPDATE on stream 0" do
    served(Peer.new, H2::WindowUpdateFrame.new(0_u32, 1_u32), H2::PingFrame.new(7_u64))
      .should eq [H2::PingFrame.new(7_u64, ack: true)] of H2::Frame
  end

  it_satisfies "H2SPEC-generic-3.9-2", "accepts WINDOW_UPDATE on stream 1" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1), H2::WindowUpdateFrame.new(1_u32, 1_u32)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.10-1", "accepts a CONTINUATION frame" do
    peer = Peer.new
    block = peer.block(C.request)
    response_on?(served(peer, H2::HeadersFrame.new(1_u32, block[0, 5], end_stream: true, end_headers: false),
      H2::ContinuationFrame.new(1_u32, block[5, block.size - 5])), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-3.10-2", "accepts several CONTINUATION frames" do
    peer = Peer.new
    block = peer.block(C.request)
    response_on?(served(peer, H2::HeadersFrame.new(1_u32, block[0, 5], end_stream: true, end_headers: false),
      H2::ContinuationFrame.new(1_u32, block[5, 5], end_headers: false),
      H2::ContinuationFrame.new(1_u32, block[10, block.size - 10])), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-4-1", "answers a GET request" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1)), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-4-2", "answers a HEAD request" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "HEAD"))), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-4-3", "answers a POST request" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "POST"), end_stream: false), data(1, "test")), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-4-4", "answers a POST request with trailers" do
    peer = Peer.new
    response_on?(served(peer, peer.headers(1, C.request("/", "POST") + [C.header("trailer", "x-test")],
      end_stream: false), data(1, "test", false), peer.headers(1, [C.header("x-test", "ok")])), 1).should be_true
  end

  {
    "H2SPEC-generic-5-1"  => Bytes[0xba],
    "H2SPEC-generic-5-2"  => Bytes[0x40, 0x87, 0xb5, 0x05, 0xb1, 0x61, 0xcc, 0x5a, 0x93, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-3"  => Bytes[0x40, 0x0a, 0x75, 0x73, 0x65, 0x72, 0x2d, 0x61, 0x67, 0x65, 0x6e, 0x74, 0x06, 0x68, 0x32, 0x73, 0x70, 0x65, 0x63],
    "H2SPEC-generic-5-4"  => Bytes[0x40, 0x06, 0x78, 0x2d, 0x74, 0x65, 0x73, 0x74, 0x06, 0x68, 0x32, 0x73, 0x70, 0x65, 0x63],
    "H2SPEC-generic-5-5"  => Bytes[0x40, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-6"  => Bytes[0x00, 0x0a, 0x75, 0x73, 0x65, 0x72, 0x2d, 0x61, 0x67, 0x65, 0x6e, 0x74, 0x06, 0x68, 0x32, 0x73, 0x70, 0x65, 0x63],
    "H2SPEC-generic-5-7"  => Bytes[0x00, 0x87, 0xb5, 0x05, 0xb1, 0x61, 0xcc, 0x5a, 0x93, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-8"  => Bytes[0x00, 0x06, 0x78, 0x2d, 0x74, 0x65, 0x73, 0x74, 0x06, 0x68, 0x32, 0x73, 0x70, 0x65, 0x63],
    "H2SPEC-generic-5-9"  => Bytes[0x00, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-10" => Bytes[0x10, 0x0a, 0x75, 0x73, 0x65, 0x72, 0x2d, 0x61, 0x67, 0x65, 0x6e, 0x74, 0x06, 0x68, 0x32, 0x73, 0x70, 0x65, 0x63],
    "H2SPEC-generic-5-11" => Bytes[0x10, 0x87, 0xb5, 0x05, 0xb1, 0x61, 0xcc, 0x5a, 0x93, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-12" => Bytes[0x10, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x84, 0x9c, 0x48, 0xac, 0xa4],
    "H2SPEC-generic-5-13" => Bytes[0x10, 0x85, 0xf2, 0xb2, 0x4a, 0x84, 0xff, 0x84, 0x9c, 0x48, 0xac, 0xa4],
  }.each do |id, representation|
    it_satisfies id, "accepts the HPACK representation of #{id}" do
      response_on?(generic_hpack_answer(representation), 1).should be_true
    end
  end

  it_satisfies "H2SPEC-generic-5-14", "accepts a dynamic table size update" do
    response_on?(generic_hpack_answer(Bytes[0x3f, 0x61], prefix: true), 1).should be_true
  end

  it_satisfies "H2SPEC-generic-5-15", "accepts several dynamic table size updates" do
    response_on?(generic_hpack_answer(Bytes[0x3f, 0x61, 0x3f, 0xe1, 0x1f], prefix: true), 1).should be_true
  end
end
