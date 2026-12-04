require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

private def limits(**options) : H2::ConnectionLimits
  H2::ConnectionLimits.custom(**options)
end

# Feeds *bytes* and returns the connection's final answer and the number of
# frames it took before the connection ended (or all of them).
private def replay(peer : Peer, list_of_frames : Array(H2::Frame)) : {String, Int32}
  list_of_frames.each_with_index do |frame, index|
    peer.send(frame)
    if code = C.goaway_code(peer.frames)
      return {"connection #{code}", index + 1} unless code.no_error?
    end
  end
  {"ok", list_of_frames.size}
end

# HEADERS then RST_STREAM on each of *count* new streams (CVE-2023-44487).
private def rapid_reset_frames(peer : Peer, count : Int32, first_stream : Int32 = 1) : Array(H2::Frame)
  list_of_frames = [] of H2::Frame
  count.times do |index|
    stream_id = first_stream + 2 * index
    list_of_frames << peer.headers(stream_id, end_stream: false)
    list_of_frames << H2::RstStreamFrame.new(stream_id.to_u32, H2::ErrorCode::Cancel)
  end
  list_of_frames
end

describe "Mica::HTTP2::Connection attack replays (plan section 2.4)" do
  it_satisfies "H2-ATTACK-rapid-reset", "ends a Rapid Reset flood with ENHANCE_YOUR_CALM once resets pass the window's limits" do
    peer = Peer.new
    result, frames_taken = replay(peer, rapid_reset_frames(peer, 1_000))
    result.should eq "connection EnhanceYourCalm"
    # The ratio rule trips first: the 101st reset of 101 streams.
    frames_taken.should eq 202
    C.of_type(peer.list_of_events, H2::ConnectionTerminated).last.error_code.should eq H2::ErrorCode::EnhanceYourCalm

    # A client that resets fewer than half its streams is held to the
    # absolute limit (200 per window) instead.
    peer = Peer.new(limits: limits(max_concurrent_streams: 1_000))
    list_of_frames = [] of H2::Frame
    stream_id = 1
    300.times do
      list_of_frames << peer.headers(stream_id, end_stream: true)
      list_of_frames << peer.headers(stream_id + 2, end_stream: false)
      list_of_frames << H2::RstStreamFrame.new((stream_id + 2).to_u32, H2::ErrorCode::Cancel)
      stream_id += 4
    end
    result, frames_taken = replay(peer, list_of_frames)
    result.should eq "connection EnhanceYourCalm"
    frames_taken.should eq 201 * 3
  end

  it_satisfies "H2-ATTACK-rapid-reset", "starts a new window per abuse_window of tick time, or per abuse_window_frames frames" do
    peer = Peer.new
    peer.connection.tick(0.seconds)
    stream_id = 1
    5.times do |round|
      result, _ = replay(peer, rapid_reset_frames(peer, 90, stream_id))
      result.should eq "ok"
      stream_id += 180
      peer.connection.tick(((round + 1) * 10).seconds)
    end
    # Without tick, a window lasts abuse_window_frames frames.
    peer = Peer.new(limits: limits(abuse_window_frames: 100))
    result, _ = replay(peer, rapid_reset_frames(peer, 500))
    result.should eq "ok"
  end

  it_satisfies "H2-ATTACK-made-you-reset", "counts the resets the core sends for protocol errors in the same window" do
    # MadeYouReset (CVE-2025-8671): each stream is opened, then made to fail
    # with a frame the server must reset it for.
    peer = Peer.new
    list_of_frames = [] of H2::Frame
    stream_id = 1
    150.times do
      list_of_frames << peer.headers(stream_id, end_stream: true)
      list_of_frames << H2::DataFrame.new(stream_id.to_u32, "x".to_slice) # half-closed (remote): STREAM_CLOSED
      stream_id += 2
    end
    result, frames_taken = replay(peer, list_of_frames)
    result.should eq "connection EnhanceYourCalm"
    frames_taken.should eq 202

    # Mixed with the peer's own resets, they share one count.
    peer = Peer.new(limits: limits(reset_ratio_floor: 1_000, max_concurrent_streams: 1_000))
    list_of_frames = [] of H2::Frame
    stream_id = 1
    150.times do
      list_of_frames << peer.headers(stream_id, end_stream: false)
      list_of_frames << H2::WindowUpdateFrame.new(stream_id.to_u32, H2::MAX_WINDOW_SIZE) # FLOW_CONTROL_ERROR reset
      list_of_frames << peer.headers(stream_id + 2, end_stream: false)
      list_of_frames << H2::RstStreamFrame.new((stream_id + 2).to_u32, H2::ErrorCode::Cancel)
      stream_id += 4
    end
    result, frames_taken = replay(peer, list_of_frames)
    result.should eq "connection EnhanceYourCalm"
    frames_taken.should eq 100 * 4 + 2
  end

  it_satisfies "H2-ATTACK-control-flood", "ends PING, SETTINGS, PRIORITY and empty DATA floods past 1,000 control frames per window" do
    [
      ->(index : Int32) { H2::PingFrame.new(index.to_u64).as(H2::Frame) },
      ->(_index : Int32) { H2::SettingsFrame.new.as(H2::Frame) },
      ->(index : Int32) { H2::PriorityFrame.new((index * 2 + 1).to_u32, H2::Priority.new(0_u32, 1_u8)).as(H2::Frame) },
    ].each do |make|
      peer = Peer.new
      result, frames_taken = replay(peer, Array(H2::Frame).new(1_100) { |index| make.call(index) })
      result.should eq "connection EnhanceYourCalm"
      # The handshake's SETTINGS and acknowledgment count too.
      (999..1_001).should contain frames_taken
    end
    peer = Peer.new
    peer.request(1, end_stream: false)
    result, frames_taken = replay(peer, Array(H2::Frame).new(1_100) { H2::DataFrame.new(1_u32, Bytes.empty).as(H2::Frame) })
    result.should eq "connection EnhanceYourCalm"
    (998..1_001).should contain frames_taken
    # Spread over windows, the same frames are fine.
    peer = Peer.new
    peer.connection.tick(0.seconds)
    4.times do |round|
      result, _ = replay(peer, Array(H2::Frame).new(900) { |index| H2::PingFrame.new(index.to_u64).as(H2::Frame) })
      result.should eq "ok"
      peer.connection.tick(((round + 1) * 10).seconds)
    end
  end

  it_satisfies "H2-ATTACK-continuation-flood", "ends a CONTINUATION flood with ENHANCE_YOUR_CALM at the frame or byte limit" do
    peer = Peer.new
    list_of_frames = [peer.headers(1, end_headers: false).as(H2::Frame)]
    100.times { list_of_frames << H2::ContinuationFrame.new(1_u32, Bytes.empty, end_headers: false) }
    result, frames_taken = replay(peer, list_of_frames)
    result.should eq "connection EnhanceYourCalm"
    frames_taken.should eq 1 + 17
    peer = Peer.new
    list_of_frames = [H2::HeadersFrame.new(1_u32, Bytes.new(16_000, 0x82_u8), end_headers: false).as(H2::Frame)]
    10.times { list_of_frames << H2::ContinuationFrame.new(1_u32, Bytes.new(16_000, 0x82_u8), end_headers: false) }
    result, frames_taken = replay(peer, list_of_frames)
    result.should eq "connection EnhanceYourCalm"
    frames_taken.should eq 3
  end

  it_satisfies "H2-ATTACK-hpack-bomb", "answers a header list that expands past the limit with 431 and keeps the connection" do
    peer = Peer.new
    # One 4,000-byte entry, then 100 references to it: a 214-byte block
    # that decodes to 400 KB.
    io = IO::Memory.new
    io.write(peer.block(C.request))
    io.write_byte(0x40_u8)
    io.write_byte(0x01_u8)
    io.write_byte('x'.ord.to_u8)
    io.write_byte(0x7f_u8)
    remaining = 4_000 - 127
    while remaining >= 128
      io.write_byte(((remaining & 0x7f) | 0x80).to_u8)
      remaining >>= 7
    end
    io.write_byte(remaining.to_u8)
    io.write(Bytes.new(4_000, 'a'.ord.to_u8))
    100.times { io.write_byte(0xbe_u8) } # index 62: the newest dynamic entry
    events = peer.send(H2::HeadersFrame.new(1_u32, io.to_slice, end_stream: false))
    C.names(events).should eq ["StreamReset"]
    events.first.as(H2::StreamReset).error_code.should eq H2::ErrorCode::NoError
    list_of_frames = peer.frames
    peer.header_blocks(list_of_frames).should eq [[C.header(":status", "431")]]
    C.resets(list_of_frames).should eq [{1, H2::ErrorCode::NoError}]
    # The table stayed in step: the next request decodes.
    C.names(peer.request(3)).should eq ["RequestReceived", "StreamEnded"]
    # A block whose table cannot stay in step (over the encoded block limit)
    # ends the connection.
    hpack = Mica::HPACK::DecodeLimits.custom(max_header_block_bytes: 100)
    peer = Peer.new(limits: limits(hpack_limits: hpack, max_header_list_bytes: 16_384))
    C.answer(peer, H2::HeadersFrame.new(1_u32, Bytes.new(200, 0x82_u8), end_stream: true))
      .should eq "connection EnhanceYourCalm"
  end

  it_satisfies "H2-ATTACK-outbound-queue", "ends a connection whose peer leaves answers unread, and caps our DATA at the queue" do
    peer = Peer.new(limits: limits(max_outbound_queue_bytes: 1_000))
    events = [] of H2::Event
    100.times { |index| events.concat(peer.connection.receive_data(C.bytes(H2::PingFrame.new(index.to_u64)))) }
    terminated = C.of_type(events, H2::ConnectionTerminated).first
    terminated.error_code.should eq H2::ErrorCode::EnhanceYourCalm
    C.of_type(events, H2::PingReceived).size.should eq 59 # 59 * 17 bytes is the last under 1,000
    # Reading the answers resets the count.
    peer = Peer.new(limits: limits(max_outbound_queue_bytes: 1_000))
    200.times do |index|
      peer.send(H2::PingFrame.new(index.to_u64))
      peer.frames if index % 50 == 0
    end
    peer.connection.closed?.should be_false
    # send_data stops at the room left in the queue.
    peer = Peer.new(limits: limits(max_outbound_queue_bytes: 1_000))
    peer.request(1)
    peer.frames
    peer.connection.send_headers(1, C.response)
    queued = peer.connection.outbound_bytes
    peer.connection.send_data(1, Bytes.new(5_000)).should eq 1_000 - queued
    peer.connection.send_data(1, Bytes.new(5_000)).should eq 0
  end

  it_satisfies "H2-ATTACK-stream-lifetime", "sends a graceful GOAWAY at max_streams_per_connection and ignores later streams" do
    peer = Peer.new(limits: limits(max_streams_per_connection: 3))
    peer.request(1)
    peer.request(3)
    events = peer.request(5)
    C.names(events).should eq ["RequestReceived", "StreamEnded"]
    peer.frames.should eq [H2::GoawayFrame.new(5_u32, H2::ErrorCode::NoError)] of H2::Frame
    peer.request(7).should be_empty
    peer.frames.should be_empty
    3.times { |index| peer.connection.send_headers(1 + 2 * index, C.response, end_stream: true) }
    peer.connection.closed?.should be_true
  end
end
