require "./support"

private alias Level = QUIC::EncryptionLevel

# A client that gives the server credit for its streams.
private def client_with_credit(stream_credit : UInt64 = 1_048_576_u64, connection_credit : UInt64 = 4_194_304_u64,
                               bidirectional_streams : UInt64 = 16_u64,
                               unidirectional_streams : UInt64 = 16_u64) : QUICSpec::FakeClient
  QUICSpec::FakeClient.new.tap do |client|
    client.initial_max_stream_data = stream_credit
    client.initial_max_data = connection_credit
    client.initial_max_streams_bidi = bidirectional_streams
    client.initial_max_streams_uni = unidirectional_streams
  end
end

# Completes the handshake and drops its events.
private def connected(limits : QUIC::ConnectionLimits = QUIC::ConnectionLimits::PUBLIC_SERVER,
                      client : QUICSpec::FakeClient = client_with_credit) : {QUICSpec::FakeClient, QUIC::ServerConnection}
  client, connection = QUICSpec.complete_handshake(limits, client)
  connection.take_list_of_events
  {client, connection}
end

private def send_frames(client : QUICSpec::FakeClient, connection : QUIC::ServerConnection,
                        list_of_frames : Array(QUIC::Frame), now : Time::Span = 200.milliseconds) : Nil
  connection.receive_datagram(client.packet(Level::Application, list_of_frames), now)
end

# Returns every frame of every datagram the connection sends at *now*.
private def frames_sent(client : QUICSpec::FakeClient, connection : QUIC::ServerConnection,
                        now : Time::Span = 200.milliseconds) : Array(QUIC::Frame)
  QUICSpec.datagrams(connection, now).flat_map { |datagram| client.open_datagram(datagram) }.flat_map(&.list_of_frames)
end

private def stream_frames_in(list_of_frames : Array(QUIC::Frame)) : Array(QUIC::StreamFrame)
  list_of_frames.compact_map(&.as?(QUIC::StreamFrame))
end

# Returns the bytes of *stream_id* the client got in *list_of_frames*,
# assembled by offset, and whether a FIN arrived.
private def assembled_stream(list_of_frames : Array(QUIC::Frame), stream_id : UInt64) : {String, Bool}
  assembled = IO::Memory.new
  received_fin = false
  stream_frames_in(list_of_frames).select(&.stream_id.==(stream_id)).sort_by(&.offset).each do |frame|
    frame.offset.should eq assembled.size
    assembled.write(frame.stream_data)
    received_fin ||= frame.ends_the_stream?
  end
  {String.new(assembled.to_slice), received_fin}
end

# Sends *frame* and expects CONNECTION_CLOSE with *code*, naming the
# frame's type.
private def expect_frame_closes_with(frame : QUIC::Frame, code : QUIC::TransportErrorCode,
                                     limits : QUIC::ConnectionLimits = QUIC::ConnectionLimits::PUBLIC_SERVER,
                                     list_of_frames_before : Array(QUIC::Frame) = [] of QUIC::Frame) : Nil
  client, connection = connected(limits)
  send_frames(client, connection, list_of_frames_before) unless list_of_frames_before.empty?
  connection.take_list_of_events
  send_frames(client, connection, [frame] of QUIC::Frame, 210.milliseconds)
  closed_event = connection.take_list_of_events.compact_map(&.as?(QUIC::ConnectionClosed)).first
  closed_event.transport_error_code.should eq code
  closed_event.closed_by_peer?.should be_false
  close_frame = QUICSpec.connection_close_in(client, QUICSpec.datagrams(connection, 220.milliseconds))
  close_frame.transport_error_code.should eq code
  close_frame.offending_frame_type.should eq frame.frame_type
  connection.closed?.should be_true
end

private def stream_frame(stream_id : Int, offset : Int, text : String, *, fin : Bool = false) : QUIC::StreamFrame
  QUIC::StreamFrame.new(stream_id.to_u64, offset.to_u64, text.to_slice, ends_the_stream: fin)
end

private def acknowledge_everything(client : QUICSpec::FakeClient, connection : QUIC::ServerConnection, now : Time::Span) : Nil
  send_frames(client, connection, [client.ack_frame_for!(Level::Application)] of QUIC::Frame, now)
end

describe "Mica::QUIC::ServerConnection streams" do
  it_satisfies({"QUIC-9000-2.1-stream-types", "QUIC-9000-3.2-implicit-open", "QUIC-9000-2.2-ordered-delivery"},
    "opens the client's lower-numbered streams of a type with the one named, and delivers its bytes") do
    client, connection = connected
    send_frames(client, connection, [stream_frame(8, 0, "hello", fin: true)] of QUIC::Frame)
    events = connection.take_list_of_events
    events.compact_map(&.as?(QUIC::StreamOpened)).map(&.stream_id).should eq [0_u64, 4_u64, 8_u64]
    data_event = events.compact_map(&.as?(QUIC::StreamDataReceived)).first
    data_event.stream_id.should eq 8
    data_event.offset.should eq 0
    String.new(data_event.stream_data).should eq "hello"
    data_event.ends_the_stream?.should be_true
    # A client unidirectional stream (type 0x02) opens on its own count.
    send_frames(client, connection, [stream_frame(6, 0, "u")] of QUIC::Frame, 210.milliseconds)
    connection.take_list_of_events.compact_map(&.as?(QUIC::StreamOpened)).map(&.stream_id).should eq [2_u64, 6_u64]
    QUIC::StreamType.of(6_u64).client_initiated_unidirectional?.should be_true
    QUIC::StreamType.of(7_u64).server_initiated_unidirectional?.should be_true
    QUIC::StreamType.of(5_u64).server_initiated_bidirectional?.should be_true
  end

  it_satisfies "QUIC-9000-2.2-ordered-delivery", "reassembles out-of-order and repeated STREAM frames and delivers each byte once, in order" do
    client, connection = connected
    send_frames(client, connection, [stream_frame(0, 5, "world"), stream_frame(0, 12, "!", fin: true)] of QUIC::Frame)
    connection.take_list_of_events.compact_map(&.as?(QUIC::StreamDataReceived)).should be_empty
    send_frames(client, connection, [stream_frame(0, 0, "hello"), stream_frame(0, 3, "lowor")] of QUIC::Frame, 210.milliseconds)
    send_frames(client, connection, [stream_frame(0, 10, " ?")] of QUIC::Frame, 220.milliseconds)
    list_of_events = connection.take_list_of_events.compact_map(&.as?(QUIC::StreamDataReceived))
    list_of_events.map { |event| {event.offset, String.new(event.stream_data), event.ends_the_stream?} }.should eq [
      {0_u64, "helloworld", false}, {10_u64, " ?!", true},
    ]
    # Bytes already delivered arrive again: nothing more is delivered.
    send_frames(client, connection, [stream_frame(0, 0, "hello")] of QUIC::Frame, 230.milliseconds)
    connection.take_list_of_events.compact_map(&.as?(QUIC::StreamDataReceived)).should be_empty
  end

  it_satisfies({"QUIC-9000-3.1-send-states", "QUIC-9000-3.3-stream-closure"},
    "sends queued bytes and a FIN on the client's stream, and forgets the stream once both directions end") do
    client, connection = connected
    send_frames(client, connection, [stream_frame(0, 0, "ping", fin: true)] of QUIC::Frame)
    connection.take_list_of_events
    connection.mark_stream_data_consumed(0_u64, 4)
    connection.queue_stream_data(0_u64, "pong".to_slice, ends_the_stream: true).should be_true
    expect_raises(ArgumentError, /already ended/) { connection.queue_stream_data(0_u64, "more".to_slice) }
    sent_frames = frames_sent(client, connection, 210.milliseconds)
    assembled_stream(sent_frames, 0_u64).should eq({"pong", true})
    connection.open_stream_count.should eq 1
    acknowledge_everything(client, connection, 230.milliseconds)
    connection.open_stream_count.should eq 0
    # A repeated frame for the forgotten stream is ignored.
    send_frames(client, connection, [stream_frame(0, 0, "ping", fin: true)] of QUIC::Frame, 240.milliseconds)
    connection.take_list_of_events.should be_empty
    connection.closed?.should be_false
    # Once all is acknowledged, more bytes for it are refused quietly.
    connection.queue_stream_data(0_u64, "late".to_slice).should be_false
  end

  it_satisfies "QUIC-9000-4.6-max-streams", "raises the client's stream limit with MAX_STREAMS as its streams close" do
    limits = QUIC::ConnectionLimits.custom(initial_max_streams_bidi: 4_u64)
    client, connection = connected(limits)
    [0, 4].each do |stream_id|
      send_frames(client, connection, [stream_frame(stream_id, 0, "x", fin: true)] of QUIC::Frame)
      connection.queue_stream_data(stream_id.to_u64, "y".to_slice, ends_the_stream: true)
    end
    sent_frames = frames_sent(client, connection, 210.milliseconds)
    sent_frames.compact_map(&.as?(QUIC::MaxStreamsFrame)).should be_empty
    acknowledge_everything(client, connection, 230.milliseconds)
    # Two of four closed: the limit moves to 6.
    max_streams = frames_sent(client, connection, 240.milliseconds).compact_map(&.as?(QUIC::MaxStreamsFrame)).first
    max_streams.for_bidirectional_streams?.should be_true
    max_streams.maximum_streams.should eq 6
    # Stream 20 (index 5) is now within the limit.
    send_frames(client, connection, [stream_frame(20, 0, "z")] of QUIC::Frame, 250.milliseconds)
    connection.closed?.should be_false
  end

  it_satisfies "QUIC-9000-4.6-stream-limit-error", "closes with STREAM_LIMIT_ERROR when the client opens a stream past the limit" do
    limits = QUIC::ConnectionLimits.custom(initial_max_streams_bidi: 4_u64, initial_max_streams_uni: 2_u64)
    expect_frame_closes_with(stream_frame(16, 0, "x"), QUIC::TransportErrorCode::StreamLimitError, limits)
    expect_frame_closes_with(stream_frame(10, 0, "x"), QUIC::TransportErrorCode::StreamLimitError, limits)
    expect_frame_closes_with(QUIC::StopSendingFrame.new(16_u64, 0_u64), QUIC::TransportErrorCode::StreamLimitError, limits)
  end

  it_satisfies "QUIC-9000-19-stream-state-error",
    "closes with STREAM_STATE_ERROR for a frame on a stream whose direction or state forbids it" do
    code = QUIC::TransportErrorCode::StreamStateError
    # Section 19.8: STREAM on a send-only stream, and on a server stream not yet opened.
    expect_frame_closes_with(stream_frame(3, 0, "x"), code)
    expect_frame_closes_with(stream_frame(1, 0, "x"), code)
    # Section 19.4: RESET_STREAM on a send-only stream.
    expect_frame_closes_with(QUIC::ResetStreamFrame.new(3_u64, 0_u64, 0_u64), code)
    # Section 19.13: STREAM_DATA_BLOCKED on a send-only stream.
    expect_frame_closes_with(QUIC::StreamDataBlockedFrame.new(3_u64, 0_u64), code)
    # Sections 19.5 and 19.10: STOP_SENDING and MAX_STREAM_DATA on a
    # receive-only stream, and on a server stream not yet opened.
    expect_frame_closes_with(QUIC::StopSendingFrame.new(2_u64, 0_u64), code)
    expect_frame_closes_with(QUIC::MaxStreamDataFrame.new(2_u64, 10_u64), code)
    expect_frame_closes_with(QUIC::StopSendingFrame.new(1_u64, 0_u64), code)
    expect_frame_closes_with(QUIC::MaxStreamDataFrame.new(5_u64, 10_u64), code)
  end

  it_satisfies "QUIC-9000-4.1-flow-control-error", "closes with FLOW_CONTROL_ERROR when the client sends past a stream's or the connection's limit" do
    code = QUIC::TransportErrorCode::FlowControlError
    stream_limits = QUIC::ConnectionLimits.custom(initial_max_stream_data: 1_000_u64)
    expect_frame_closes_with(stream_frame(0, 990, "12345678901"), code, stream_limits)
    expect_frame_closes_with(QUIC::ResetStreamFrame.new(0_u64, 0_u64, 1_001_u64), code, stream_limits)
    # Two streams of 1,000 bytes fill a 2,000-byte connection; one more byte is over.
    connection_limits = QUIC::ConnectionLimits.custom(initial_max_data: 2_000_u64, initial_max_stream_data: 1_000_u64)
    list_of_frames_before = [QUIC::StreamFrame.new(0_u64, 0_u64, Bytes.new(1_000)),
                             QUIC::StreamFrame.new(4_u64, 0_u64, Bytes.new(1_000))] of QUIC::Frame
    expect_frame_closes_with(stream_frame(8, 0, "x"), code, connection_limits, list_of_frames_before)
    # A RESET_STREAM's final size counts toward the connection's limit too.
    expect_frame_closes_with(QUIC::ResetStreamFrame.new(8_u64, 0_u64, 1_u64), code, connection_limits, list_of_frames_before)
  end

  it_satisfies "QUIC-9000-4.5-final-size-error", "closes with FINAL_SIZE_ERROR when the final size changes or data passes it" do
    code = QUIC::TransportErrorCode::FinalSizeError
    finished = [stream_frame(0, 0, "0123456789", fin: true)] of QUIC::Frame
    received_twenty = [stream_frame(0, 10, "0123456789")] of QUIC::Frame
    # Data past a final size, a FIN that moves it, a FIN below bytes received.
    expect_frame_closes_with(stream_frame(0, 8, "abcd"), code, list_of_frames_before: finished)
    expect_frame_closes_with(stream_frame(0, 10, "ab", fin: true), code, list_of_frames_before: finished)
    expect_frame_closes_with(stream_frame(0, 0, "0123456789", fin: true), code, list_of_frames_before: received_twenty)
    # A RESET_STREAM with another final size, or one below bytes received.
    expect_frame_closes_with(QUIC::ResetStreamFrame.new(0_u64, 0_u64, 12_u64), code, list_of_frames_before: finished)
    expect_frame_closes_with(QUIC::ResetStreamFrame.new(0_u64, 0_u64, 10_u64), code, list_of_frames_before: received_twenty)
  end

  it_satisfies "QUIC-9000-21.7-reassembly-bound", "closes with INTERNAL_ERROR when out-of-order data would open more reassembly holes than the limit" do
    limits = QUIC::ConnectionLimits.custom(max_stream_reassembly_gaps: 2)
    list_of_frames_before = [stream_frame(0, 10, "a"), stream_frame(0, 20, "b"), stream_frame(0, 21, "c")] of QUIC::Frame
    expect_frame_closes_with(stream_frame(0, 30, "d"), QUIC::TransportErrorCode::InternalError, limits, list_of_frames_before)
    expect_raises(ArgumentError, /max_stream_reassembly_gaps/) { QUIC::ConnectionLimits.custom(max_stream_reassembly_gaps: 0) }
  end

  it_satisfies({"QUIC-9000-3.5-stop-sending-reset", "QUIC-9000-19.4-reset-stream-unchanged"},
    "answers STOP_SENDING with RESET_STREAM carrying its error code, and resends the same RESET_STREAM when it is lost") do
    client, connection = connected
    stream_id = connection.open_bidirectional_stream.should_not be_nil
    stream_id.should eq 1
    connection.queue_stream_data(stream_id, "0123456789".to_slice)
    stream_frames_in(frames_sent(client, connection, 210.milliseconds)).map(&.stream_data.size).should eq [10]
    send_frames(client, connection, [QUIC::StopSendingFrame.new(stream_id, 77_u64)] of QUIC::Frame, 220.milliseconds)
    stop_event = connection.take_list_of_events.compact_map(&.as?(QUIC::StopSendingReceived)).first
    stop_event.stream_id.should eq stream_id
    stop_event.application_protocol_error_code.should eq 77
    connection.queue_stream_data(stream_id, "dropped".to_slice).should be_false
    reset_frame = frames_sent(client, connection, 230.milliseconds).compact_map(&.as?(QUIC::ResetStreamFrame)).first
    {reset_frame.stream_id, reset_frame.application_protocol_error_code, reset_frame.final_size}.should eq({stream_id, 77_u64, 10_u64})
    # The packet with the RESET_STREAM is lost by the time threshold: the
    # same frame goes out again, and the stream bytes never do.
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    resent_frames = frames_sent(client, connection, deadline)
    resent_reset = resent_frames.compact_map(&.as?(QUIC::ResetStreamFrame)).first
    resent_reset.should eq reset_frame
    stream_frames_in(resent_frames).should be_empty
  end

  it_satisfies "QUIC-9000-3.5-stop-sending-reset", "lets the application reset a stream and stop the client sending, with its error codes" do
    client, connection = connected
    send_frames(client, connection, [stream_frame(0, 0, "abc")] of QUIC::Frame)
    connection.take_list_of_events
    connection.reset_stream(0_u64, 5_u64).should be_true
    connection.reset_stream(0_u64, 6_u64).should be_false
    connection.stop_sending(0_u64, 9_u64).should be_true
    sent_frames = frames_sent(client, connection, 210.milliseconds)
    sent_frames.compact_map(&.as?(QUIC::ResetStreamFrame)).map { |frame| {frame.stream_id, frame.application_protocol_error_code, frame.final_size} }.should eq [{0_u64, 5_u64, 0_u64}]
    sent_frames.compact_map(&.as?(QUIC::StopSendingFrame)).map { |frame| {frame.stream_id, frame.application_protocol_error_code} }.should eq [{0_u64, 9_u64}]
    # Bytes after STOP_SENDING are discarded, not delivered.
    send_frames(client, connection, [stream_frame(0, 3, "def")] of QUIC::Frame, 220.milliseconds)
    connection.take_list_of_events.compact_map(&.as?(QUIC::StreamDataReceived)).should be_empty
    # The client resets the stream: the application hears of it once.
    send_frames(client, connection, [QUIC::ResetStreamFrame.new(0_u64, 9_u64, 6_u64)] of QUIC::Frame, 230.milliseconds)
    reset_event = connection.take_list_of_events.compact_map(&.as?(QUIC::StreamReset)).first
    {reset_event.stream_id, reset_event.application_protocol_error_code, reset_event.final_size}.should eq({0_u64, 9_u64, 6_u64})
    expect_raises(ArgumentError, /never opened/) { connection.reset_stream(1_u64, 0_u64) }
    expect_raises(ArgumentError, /cannot send/) { connection.queue_stream_data(2_u64, Bytes.empty) }
    expect_raises(ArgumentError, /receives nothing/) { connection.mark_stream_data_consumed(3_u64, 1) }
  end

  it_satisfies({"QUIC-9000-4.2-credit-updates", "QUIC-9000-13.3-max-data-resend"},
    "sends MAX_STREAM_DATA and MAX_DATA once the application consumed more than half a window, and resends the current limit when one is lost") do
    limits = QUIC::ConnectionLimits.custom(initial_max_data: 2_000_u64, initial_max_stream_data: 1_000_u64)
    client, connection = connected(limits)
    send_frames(client, connection, [QUIC::StreamFrame.new(0_u64, 0_u64, Bytes.new(600))] of QUIC::Frame)
    connection.take_list_of_events.compact_map(&.as?(QUIC::StreamDataReceived)).sum(&.stream_data.size).should eq 600
    # 400 of 1,000 consumed: under half, nothing to send.
    connection.mark_stream_data_consumed(0_u64, 400)
    frames_sent(client, connection, 210.milliseconds).compact_map(&.as?(QUIC::MaxStreamDataFrame)).should be_empty
    # 600 consumed: the stream limit moves to 1,600 (connection 2,000 - 600
    # still holds more than half its window).
    connection.mark_stream_data_consumed(0_u64, 200)
    list_of_frames = frames_sent(client, connection, 220.milliseconds)
    list_of_frames.compact_map(&.as?(QUIC::MaxStreamDataFrame)).map { |frame| {frame.stream_id, frame.maximum_stream_data} }.should eq [{0_u64, 1_600_u64}]
    list_of_frames.compact_map(&.as?(QUIC::MaxDataFrame)).should be_empty
    send_frames(client, connection, [QUIC::StreamFrame.new(4_u64, 0_u64, Bytes.new(500))] of QUIC::Frame, 230.milliseconds)
    connection.mark_stream_data_consumed(4_u64, 500)
    # 1,100 of the connection's 2,000 consumed: MAX_DATA 3,100.
    max_data = frames_sent(client, connection, 240.milliseconds).compact_map(&.as?(QUIC::MaxDataFrame)).first
    max_data.maximum_data.should eq 3_100
    # The client acknowledges only a later packet: the packets before it,
    # the one with MAX_DATA among them, are lost to the thresholds, and
    # the current limit goes out again.
    send_frames(client, connection, [QUIC::PingFrame.new] of QUIC::Frame, 250.milliseconds)
    frames_sent(client, connection, 250.milliseconds)
    largest_sent = client.ack_frame_for!(Level::Application).largest_acknowledged
    later_ack = QUIC::AckFrame.from_list_of_packet_number_ranges([{largest_sent, largest_sent}], 0_u64)
    send_frames(client, connection, [later_ack] of QUIC::Frame, 400.milliseconds)
    resent_frames = frames_sent(client, connection, 400.milliseconds)
    3.times do
      break if resent_frames.any?(QUIC::MaxDataFrame)
      deadline = connection.next_deadline.should_not be_nil
      connection.handle_deadline(deadline)
      resent_frames.concat(frames_sent(client, connection, deadline))
    end
    resent_frames.compact_map(&.as?(QUIC::MaxDataFrame)).map(&.maximum_data).should eq [3_100_u64]
  end

  it_satisfies({"QUIC-9000-4.1-blocked-signals", "QUIC-9000-4.1-credit-only-rises"},
    "stops at the client's stream and connection credit, says so with STREAM_DATA_BLOCKED and DATA_BLOCKED, and resumes when MAX_* frames raise it") do
    client, connection = connected(client: client_with_credit(stream_credit: 100_u64, connection_credit: 250_u64))
    stream_id = connection.open_bidirectional_stream.should_not be_nil
    connection.queue_stream_data(stream_id, Bytes.new(300, 0x61))
    list_of_frames = frames_sent(client, connection, 210.milliseconds)
    stream_frames_in(list_of_frames).sum(&.stream_data.size).should eq 100
    blocked = list_of_frames.compact_map(&.as?(QUIC::StreamDataBlockedFrame)).first
    {blocked.stream_id, blocked.maximum_stream_data}.should eq({stream_id, 100_u64})
    # Data held back by credit leaves the window underused (RFC 9002, section 7.8).
    connection.congestion_controller.application_limited?.should be_true
    # A smaller MAX_STREAM_DATA changes nothing; a larger one lets 150 more
    # go, the connection's 250 then stop it.
    send_frames(client, connection, [QUIC::MaxStreamDataFrame.new(stream_id, 50_u64)] of QUIC::Frame, 220.milliseconds)
    stream_frames_in(frames_sent(client, connection, 220.milliseconds)).should be_empty
    send_frames(client, connection, [QUIC::MaxStreamDataFrame.new(stream_id, 1_000_u64)] of QUIC::Frame, 230.milliseconds)
    list_of_frames = frames_sent(client, connection, 230.milliseconds)
    stream_frames_in(list_of_frames).sum(&.stream_data.size).should eq 150
    list_of_frames.compact_map(&.as?(QUIC::DataBlockedFrame)).map(&.maximum_data).should eq [250_u64]
    send_frames(client, connection, [QUIC::MaxDataFrame.new(100_u64)] of QUIC::Frame, 240.milliseconds)
    stream_frames_in(frames_sent(client, connection, 240.milliseconds)).should be_empty
    send_frames(client, connection, [QUIC::MaxDataFrame.new(10_000_u64)] of QUIC::Frame, 250.milliseconds)
    stream_frames_in(frames_sent(client, connection, 250.milliseconds)).sum(&.stream_data.size).should eq 50
  end

  it_satisfies "QUIC-9000-4.6-streams-blocked", "returns no stream past the client's stream limit, sends STREAMS_BLOCKED, and opens again after MAX_STREAMS" do
    client, connection = connected(client: client_with_credit(bidirectional_streams: 1_u64, unidirectional_streams: 0_u64))
    connection.open_bidirectional_stream.should eq 1
    connection.open_bidirectional_stream.should be_nil
    connection.open_unidirectional_stream.should be_nil
    list_of_frames = frames_sent(client, connection, 210.milliseconds)
    list_of_frames.compact_map(&.as?(QUIC::StreamsBlockedFrame)).map { |frame| {frame.for_bidirectional_streams?, frame.maximum_streams} }.should eq [
      {true, 1_u64}, {false, 0_u64},
    ]
    send_frames(client, connection, [QUIC::MaxStreamsFrame.new(true, 2_u64), QUIC::MaxStreamsFrame.new(false, 1_u64)] of QUIC::Frame, 220.milliseconds)
    connection.open_bidirectional_stream.should eq 5
    connection.open_unidirectional_stream.should eq 3
  end

  it_satisfies({"QUIC-9000-19.8-stream-frames-fill-packets", "QUIC-9000-2.2-stream-multiplexing"},
    "fills each packet to the byte with STREAM frames, taking turns between streams with data") do
    client, connection = connected
    first_stream = connection.open_bidirectional_stream.should_not be_nil
    second_stream = connection.open_bidirectional_stream.should_not be_nil
    first_payload = Bytes.new(5_000) { |index| (index % 251).to_u8 }
    second_payload = Bytes.new(5_000) { |index| (index % 241).to_u8 }
    connection.queue_stream_data(first_stream, first_payload, ends_the_stream: true)
    connection.queue_stream_data(second_stream, second_payload, ends_the_stream: true)
    datagrams = QUICSpec.datagrams(connection, 210.milliseconds)
    datagrams.size.should be >= 9
    # Every datagram but the last is full.
    datagrams[0...-1].each(&.size.should(eq(1_200)))
    list_of_packets = datagrams.flat_map { |datagram| client.open_datagram(datagram) }
    owners = list_of_packets.map { |packet| stream_frames_in(packet.list_of_frames).first.stream_id }
    owners.first(4).should eq [first_stream, second_stream, first_stream, second_stream]
    list_of_frames = list_of_packets.flat_map(&.list_of_frames)
    assembled_first, first_fin = assembled_stream(list_of_frames, first_stream)
    assembled_first.to_slice.should eq first_payload
    first_fin.should be_true
    assembled_second, second_fin = assembled_stream(list_of_frames, second_stream)
    assembled_second.to_slice.should eq second_payload
    second_fin.should be_true
  end

  it_satisfies({"QUIC-9000-13.3-stream-retransmission", "QUIC-9000-13.3-retransmit-as-new-frames"},
    "sends the bytes of a lost packet again in new STREAM frames, and not once they are acknowledged") do
    client, connection = connected
    stream_id = connection.open_bidirectional_stream.should_not be_nil
    payload = Bytes.new(4_000) { |index| (index % 199).to_u8 }
    connection.queue_stream_data(stream_id, payload, ends_the_stream: true)
    datagrams = QUICSpec.datagrams(connection, 210.milliseconds)
    list_of_packets = datagrams.flat_map { |datagram| client.open_datagram(datagram) }
    first_packet = list_of_packets.find! { |packet| stream_frames_in(packet.list_of_frames).any? }
    lost_frame = stream_frames_in(first_packet.list_of_frames).first
    # The client acknowledges every later packet: the first is lost by the
    # packet threshold.
    largest = list_of_packets.max_of(&.packet_number)
    ack = QUIC::AckFrame.from_list_of_packet_number_ranges([{first_packet.packet_number + 1, largest}], 0_u64)
    send_frames(client, connection, [ack] of QUIC::Frame, 260.milliseconds)
    resent_packets = QUICSpec.datagrams(connection, 260.milliseconds).flat_map { |datagram| client.open_datagram(datagram) }
    resent_frames = stream_frames_in(resent_packets.flat_map(&.list_of_frames))
    # The lost range comes back whole and unchanged, in as many frames as
    # the new packets' room needs.
    resent_frames.first.offset.should eq lost_frame.offset
    resent_bytes = IO::Memory.new
    resent_frames.sort_by(&.offset).each do |frame|
      frame.offset.should eq lost_frame.offset + resent_bytes.size
      resent_bytes.write(frame.stream_data)
    end
    resent_bytes.to_slice.should eq lost_frame.stream_data
    resent_packets.first.packet_number.should be > largest
    # Every byte acknowledged, the stream's sending part is done.
    acknowledge_everything(client, connection, 300.milliseconds)
    connection.queue_stream_data(stream_id, "x".to_slice).should be_false
  end

  it_satisfies({"QUIC-9000-2.2-stream-multiplexing", "QUIC-9000-4.2-credit-updates"},
    "echoes 64 parallel client streams byte for byte through the connection and stream windows") do
    client, connection = connected(client: client_with_credit(bidirectional_streams: 0_u64))
    stream_count = 64
    stream_bytesize = 24_000
    list_of_payloads = Array.new(stream_count) { |index| Bytes.new(stream_bytesize) { |offset| ((offset * 7 + index) % 256).to_u8 } }
    list_of_sent_offsets = Array.new(stream_count, 0)
    list_of_echoes = Array.new(stream_count) { {} of UInt64 => Bytes }
    list_of_echo_fins = Array.new(stream_count, false)
    max_data = 1_048_576_u64
    list_of_max_stream_data = Array.new(stream_count, 262_144_u64)
    now = 200.milliseconds
    steps = 0
    until list_of_echo_fins.all? || steps > 4_000
      steps += 1
      now += 2.milliseconds
      # The client sends up to four packets per step, round-robin, within the
      # server's credit, each with an ACK of what it has received.
      4.times do
        stream_index = (0...stream_count).find { |index| list_of_sent_offsets[index] < stream_bytesize && list_of_sent_offsets[index] < list_of_max_stream_data[index] }
        break unless stream_index
        offset = list_of_sent_offsets[stream_index]
        bytesize = {1_000, stream_bytesize - offset, (list_of_max_stream_data[stream_index] - offset).to_i32}.min
        total_sent = list_of_sent_offsets.sum.to_u64
        bytesize = {bytesize, (max_data - total_sent).to_i32}.min
        break if bytesize <= 0
        list_of_frames = [QUIC::StreamFrame.new((stream_index * 4).to_u64, offset.to_u64, list_of_payloads[stream_index][offset, bytesize],
          ends_the_stream: offset + bytesize == stream_bytesize)] of QUIC::Frame
        if ack = client.ack_frame_for(Level::Application)
          list_of_frames.unshift(ack)
        end
        connection.receive_datagram(client.packet(Level::Application, list_of_frames), now)
        list_of_sent_offsets[stream_index] += bytesize
      end
      connection.take_list_of_events.each do |event|
        next unless event.is_a?(QUIC::StreamDataReceived)
        connection.queue_stream_data(event.stream_id, event.stream_data, ends_the_stream: event.ends_the_stream?)
        connection.mark_stream_data_consumed(event.stream_id, event.stream_data.size)
      end
      connection.handle_deadline(now) if (deadline = connection.next_deadline) && deadline <= now
      QUICSpec.datagrams(connection, now).each do |datagram|
        client.open_datagram(datagram).each do |packet|
          packet.list_of_frames.each do |frame|
            if frame.is_a?(QUIC::StreamFrame)
              stream_index = (frame.stream_id // 4).to_i32
              list_of_echoes[stream_index][frame.offset] = frame.stream_data.dup
              list_of_echo_fins[stream_index] = true if frame.ends_the_stream?
            elsif frame.is_a?(QUIC::MaxDataFrame)
              max_data = {max_data, frame.maximum_data}.max
            elsif frame.is_a?(QUIC::MaxStreamDataFrame)
              stream_index = (frame.stream_id // 4).to_i32
              list_of_max_stream_data[stream_index] = {list_of_max_stream_data[stream_index], frame.maximum_stream_data}.max
            end
          end
        end
      end
    end
    list_of_echo_fins.all?.should be_true
    connection.closed?.should be_false
    # The connection window (1 MiB) is smaller than the 1.5 MB sent, so
    # MAX_DATA had to raise it.
    max_data.should be > 1_048_576_u64
    list_of_echoes.each_with_index do |chunks_by_offset, index|
      echoed = IO::Memory.new
      chunks_by_offset.keys.sort!.each do |offset|
        chunk = chunks_by_offset[offset]
        next if offset + chunk.size <= echoed.size
        echoed.write(chunk[(echoed.size - offset).to_i32..])
      end
      echoed.to_slice.should eq list_of_payloads[index]
    end
  end
end
