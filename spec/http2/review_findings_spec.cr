require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Findings of the independent review of mica#48 (proofs P1 to P6), each
# pinned by a spec.
describe "Mica::HTTP2::Connection review findings" do
  it_satisfies "H2-CORE-6.8-goaway", "ignores DATA and trailers on a stream above our final GOAWAY while stream 1 finishes (P1)" do
    peer = Peer.new(limits: H2::ConnectionLimits.custom(connection_window_size: 131_070))
    peer.request(1, C.request("/upload", "POST"), end_stream: false)
    connection = peer.connection
    connection.close
    connection.close
    peer.frames.should eq [H2::GoawayFrame.new(H2::MAX_STREAM_ID, H2::ErrorCode::NoError),
                           H2::GoawayFrame.new(1_u32, H2::ErrorCode::NoError)] of H2::Frame
    # The client opened stream 3 before it read the GOAWAY.
    peer.request(3, C.request("/upload", "POST"), end_stream: false).should be_empty
    window = connection.connection_receive_window
    events = [] of H2::Event
    300.times { events.concat(peer.send(H2::DataFrame.new(3_u32, Bytes.new(1_000)))) }
    events.should be_empty
    events = peer.send(peer.headers(3, [C.header("x-trailer", "1")], end_stream: true), H2::WindowUpdateFrame.new(3_u32, 5_u32),
      H2::RstStreamFrame.new(3_u32, H2::ErrorCode::Cancel))
    events.should be_empty
    list_of_frames = peer.frames
    C.resets(list_of_frames).should be_empty
    C.goaway(list_of_frames).should be_nil
    # The ignored 300,000 bytes (more than the 131,070-byte window) went back
    # to the connection window as they arrived.
    credited = list_of_frames.sum { |frame| frame.as(H2::WindowUpdateFrame).increment.to_i64 }
    credited.should be > 131_070
    connection.connection_receive_window.should eq window - 300_000 + credited
    # Stream 1 finishes, and then the connection may close.
    C.names(peer.send(H2::DataFrame.new(1_u32, "done".to_slice, end_stream: true))).should eq ["DataReceived", "StreamEnded"]
    connection.send_headers(1, C.response, end_stream: true)
    connection.closed?.should be_true
  end

  it_satisfies "H2-ATTACK-rapid-reset", "keeps a client alive through 1,000 responses that end with RST_STREAM(NO_ERROR) (P2)" do
    peer = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
    client = peer.connection
    1_000.times do
      stream_id = client.next_stream_id
      client.send_headers(stream_id, C.request("/upload", "POST"))
      client.send_data(stream_id, "part".to_slice)
      peer.frames
      events = peer.send(peer.headers(stream_id, C.response, end_stream: true),
        H2::RstStreamFrame.new(stream_id.to_u32, H2::ErrorCode::NoError))
      C.names(events).should eq ["ResponseReceived", "StreamEnded", "StreamReset"]
    end
    client.closed?.should be_false
    C.goaway(peer.frames).should be_nil
    # Resets that cut a response short still count, against the streams we opened.
    terminated = nil
    300.times do
      stream_id = client.next_stream_id
      client.send_headers(stream_id, C.request, end_stream: true)
      events = peer.send(H2::RstStreamFrame.new(stream_id.to_u32, H2::ErrorCode::Cancel))
      terminated ||= C.of_type(events, H2::ConnectionTerminated).first?
      break if terminated
    end
    terminated.should_not be_nil
  end

  it_satisfies "H2-ATTACK-rapid-reset", "counts a client's RST_STREAM(NO_ERROR) after HEADERS+END_STREAM on a server (P7)" do
    peer = Peer.new
    terminated = nil
    stream_id = 1
    300.times do
      events = peer.send(peer.headers(stream_id, end_stream: true), H2::RstStreamFrame.new(stream_id.to_u32, H2::ErrorCode::NoError))
      terminated ||= C.of_type(events, H2::ConnectionTerminated).first?
      break if terminated
      stream_id += 2
    end
    terminated.should_not be_nil
    C.goaway_code(peer.frames).should eq H2::ErrorCode::EnhanceYourCalm
  end

  it_satisfies "H2-CORE-6.8-goaway", "decodes a self-dependent HEADERS on a stream ignored after our final GOAWAY (P8b)" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    peer.connection.close
    peer.connection.close
    peer.frames
    peer.request(3, end_stream: false).should be_empty
    # The block adds x-secret to the peer encoder's table; the priority
    # makes the frame a stream error.
    block = peer.block([C.header("x-secret", "abc")])
    peer.send(H2::HeadersFrame.new(3_u32, block, end_stream: true, end_headers: true,
      priority: H2::Priority.new(3_u32, 16_u8, false))).should be_empty
    # Trailers on stream 1 index x-secret from the table, so they decode
    # only when the ignored block went through the decoder.
    events = peer.send(peer.headers(1, [C.header("x-secret", "abc")], end_stream: true))
    C.names(events).should eq ["TrailersReceived", "StreamEnded"]
    C.of_type(events, H2::TrailersReceived).first.headers.should eq [C.header("x-secret", "abc")]
    list_of_frames = peer.frames
    C.resets(list_of_frames).should be_empty
    C.goaway(list_of_frames).should be_nil
  end

  it_satisfies "H2-API-partial-frame", "reports a partly received preface as buffered (P3)" do
    connection = H2::Connection.new(H2::Role::Server, H2::ConnectionLimits::PUBLIC_SERVER)
    connection.receive_data(H2::PREFACE[0, 10])
    connection.partial_frame_buffered?.should be_true
    connection.receive_data(H2::PREFACE[10, H2::PREFACE.size - 10])
    connection.partial_frame_buffered?.should be_false
    connection.receive_data(Bytes[0, 0, 0])
    connection.partial_frame_buffered?.should be_true
  end

  it_satisfies "H2-CORE-6.5-settings", "answers a first frame that is a stream-error HEADERS with PROTOCOL_ERROR on the connection (P4)" do
    peer = Peer.new(handshake: false)
    peer.send_bytes(H2::PREFACE)
    events = peer.send(peer.headers(1, priority: H2::Priority.new(1_u32, 16_u8)))
    C.names(events).should eq ["ConnectionTerminated"]
    C.goaway_code(peer.frames).should eq H2::ErrorCode::ProtocolError
    # A PRIORITY with a bad length first is the same.
    peer = Peer.new(handshake: false)
    peer.send_bytes(H2::PREFACE)
    C.answer_bytes(peer, HTTP2Spec.raw(0x2, 0, 1_u32, Bytes[0, 0, 0, 0])).should eq "connection ProtocolError"
  end

  it_satisfies "H2-ATTACK-control-flood", "counts GOAWAY as a control frame and reports only a change (P5)" do
    peer = Peer.new
    10.times { |index| peer.request(1 + index * 2, end_stream: false) }
    peer.frames
    goaway = C.bytes(H2::GoawayFrame.new(H2::MAX_STREAM_ID, H2::ErrorCode::NoError))
    io = IO::Memory.new
    5_000.times { io.write(goaway) }
    events = peer.connection.receive_data(io.to_slice)
    C.names(events).should eq ["ConnectionTerminated", "ConnectionTerminated"]
    events.first.as(H2::ConnectionTerminated).remote?.should be_true
    events.last.as(H2::ConnectionTerminated).error_code.should eq H2::ErrorCode::EnhanceYourCalm
    # A lower last id or another code is reported again.
    peer = Peer.new
    C.names(peer.send(H2::GoawayFrame.new(9_u32, H2::ErrorCode::NoError), H2::GoawayFrame.new(9_u32, H2::ErrorCode::NoError),
      H2::GoawayFrame.new(5_u32, H2::ErrorCode::NoError), H2::GoawayFrame.new(5_u32, H2::ErrorCode::InternalError)))
      .should eq ["ConnectionTerminated", "ConnectionTerminated", "ConnectionTerminated"]
  end

  it_satisfies "H2-ATTACK-control-flood", "counts header blocks decoded and then dropped as control frames (P6)" do
    peer = Peer.new
    peer.request(1, end_stream: false)
    peer.connection.reset_stream(1)
    peer.frames
    trailer = C.bytes(peer.headers(1, [C.header("x-a", "b" * 1_000)], end_stream: true))
    io = IO::Memory.new
    5_000.times { io.write(trailer) }
    events = peer.connection.receive_data(io.to_slice)
    C.of_type(events, H2::ConnectionTerminated).first.error_code.should eq H2::ErrorCode::EnhanceYourCalm
    # Blocks ignored after our final GOAWAY count the same way.
    peer = Peer.new
    peer.connection.close(H2::ErrorCode::NoError, 0)
    peer.frames
    list_of_frames = Array(H2::Frame).new(1_100) { |index| peer.headers(1 + 2 * index).as(H2::Frame) }
    events = peer.send(*{list_of_frames[0]})
    list_of_frames[1..].each { |frame| events.concat(peer.send(frame)) }
    C.of_type(events, H2::ConnectionTerminated).first.error_code.should eq H2::ErrorCode::EnhanceYourCalm
  end
end
