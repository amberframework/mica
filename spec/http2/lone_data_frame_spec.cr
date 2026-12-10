require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer

# Small windows, so random payloads run past them, and a short abuse window
# counted in frames, so a frame one side counts and the other does not
# moves the next window's start.
private LIMITS = H2::ConnectionLimits.custom(initial_window_size: 1_000, abuse_window_frames: 37, allows_extended_connect: true)

# Everything later calls can observe, read from the core's fields: the
# windows, each stream, the abuse counters, GOAWAY state, the queue and
# where the parser stands.
private def state_of(connection : H2::Connection) : String
  String.build do |text|
    text << {connection.@connection_send_window, connection.@connection_receive_window, connection.@connection_pending_credit,
             connection.@closed_unacknowledged, connection.@terminated, connection.@goaway_phase, connection.closed?,
             connection.@frames_in_window, connection.@resets_in_window, connection.@streams_opened_in_window,
             connection.@control_frames_in_window, connection.@response_bytes_pending, connection.outbound_bytes,
             connection.partial_frame_buffered?, connection.@parser.@consumed, connection.@last_used_stream.try(&.id)}
    connection.@streams.each_value do |stream|
      text << '\n' << {stream.id, stream.state, stream.send_window, stream.receive_window, stream.unacknowledged_bytes,
                       stream.pending_credit, stream.expected_content_length, stream.received_content_bytes}
    end
  end
end

# A server with an extended CONNECT open on stream 1, its 200 sent and
# every queued frame taken.
private def peer_with_tunnel(limits : H2::ConnectionLimits = LIMITS) : Peer
  peer = Peer.new(limits: limits)
  fields = [C.header(":method", "CONNECT"), C.header(":protocol", "websocket"), C.header(":scheme", "https"),
            C.header(":path", "/socket"), C.header(":authority", "example.com")]
  peer.request(1, fields, end_stream: false)
  peer.connection.send_headers(1, C.response)
  peer.frames
  peer
end

# Feeds *bytes* through `receive_data` and acknowledges each payload, as a
# server whose application reads at once; returns what happened.
private def receive_and_acknowledge(connection : H2::Connection, bytes : Bytes) : Array(String)
  list_of_outcomes = [] of String
  connection.receive_data(bytes) do |event|
    if event.is_a?(H2::DataReceived)
      list_of_outcomes << "data #{event.stream_id} #{event.data.hexstring}"
      connection.acknowledge_received_data(event.stream_id, event.data.size)
      list_of_outcomes << "end" if event.end_stream?
    else
      list_of_outcomes << event.class.name
    end
  end
  list_of_outcomes
end

# As `receive_and_acknowledge`, trying `receive_lone_data_frame` first. Adds
# to *list_of_lone_reads* each read it took.
private def receive_lone_first(connection : H2::Connection, bytes : Bytes, list_of_lone_reads : Array(Bytes)) : Array(String)
  before = state_of(connection)
  if payload = connection.receive_lone_data_frame(bytes, 1)
    list_of_lone_reads << bytes
    # A view of the bytes, not a copy.
    payload.to_unsafe.should eq bytes.to_unsafe + H2::FRAME_HEADER_SIZE
    ["data 1 #{payload.hexstring}"]
  else
    state_of(connection).should eq before
    receive_and_acknowledge(connection, bytes)
  end
end

# Returns whether the lone path took *bytes* on a fresh tunnel, after
# checking both paths end in the same state with the same bytes queued.
private def lone_path_takes?(bytes : Bytes, limits : H2::ConnectionLimits = LIMITS, &prepare : Peer ->) : Bool
  lone, whole = {peer_with_tunnel(limits), peer_with_tunnel(limits)}.map { |peer| prepare.call(peer); peer.connection }
  list_of_lone_reads = [] of Bytes
  receive_lone_first(lone, bytes, list_of_lone_reads).should eq receive_and_acknowledge(whole, bytes)
  state_of(lone).should eq state_of(whole)
  lone.data_to_send.should eq whole.data_to_send
  !list_of_lone_reads.empty?
end

private def lone_path_takes?(bytes : Bytes, limits : H2::ConnectionLimits = LIMITS) : Bool
  lone_path_takes?(bytes, limits) { }
end

private def data(payload_bytesize : Int32, stream_id : Int32 = 1, end_stream : Bool = false, padding : Int32? = nil) : H2::DataFrame
  payload = Bytes.new(payload_bytesize) { |index| index.to_u8! }
  H2::DataFrame.new(stream_id.to_u32, payload, end_stream: end_stream, padding: padding.try(&.to_u8))
end

# One frame of a random kind, mostly a plain DATA frame on the tunnel.
private def random_frame(random : Random, peer : Peer, next_stream_id : Int32) : Bytes
  case random.rand(40)
  when 0 then C.bytes(H2::PingFrame.new(random.next_u.to_u64))
  when 1 then C.bytes(H2::WindowUpdateFrame.new(random.rand(2).to_u32, random.rand(1..500).to_u32))
  when 2 then C.bytes(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, random.rand(70_000).to_u32)]))
  when 3 then C.bytes(peer.headers(next_stream_id, end_stream: random.next_bool))
  when 4 then C.bytes(data(random.rand(50), stream_id: next_stream_id - 2))
  when 5 then C.bytes(data(random.rand(50), padding: random.rand(20)))
  when 6 then C.bytes(data(0))
  when 7 then C.bytes(data(random.rand(900..1_100)))
  when 8
    # Flags DATA does not define, or the reserved bit of the stream id.
    bytes = C.bytes(data(20))
    random.next_bool ? (bytes[4] = 0x42_u8) : (bytes[5] |= 0x80_u8)
    bytes
  when 9
    case random.rand(8)
    when 0 then C.bytes(data(10, end_stream: true))
    when 1 then C.bytes(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
    when 2 then C.bytes(H2::GoawayFrame.new(0_u32, H2::ErrorCode::NoError))
    when 3 then Bytes.new(30) { random.next_u.to_u8! }
    else        C.bytes(H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 16, false)))
    end
  else
    C.bytes(data(random.rand(1..400)))
  end
end

describe Mica::HTTP2::Connection do
  describe "#receive_lone_data_frame" do
    it_satisfies "H2-API-lone-data-frame", "takes one plain DATA frame and leaves what receive_data and an acknowledgment leave" do
      lone_path_takes?(C.bytes(data(1))).should be_true
      lone_path_takes?(C.bytes(data(499))).should be_true
      # Half the stream's window: both paths queue its WINDOW_UPDATE.
      lone_path_takes?(C.bytes(data(500))).should be_true
      lone_path_takes?(C.bytes(data(1_000))).should be_true
      reserved_bit_set = C.bytes(data(20))
      reserved_bit_set[5] |= 0x80_u8
      lone_path_takes?(reserved_bit_set).should be_true
    end

    it_satisfies "H2-API-lone-data-frame", "queues the connection's WINDOW_UPDATE at the same frame" do
      limits = H2::ConnectionLimits.custom(allows_extended_connect: true)
      lone = peer_with_tunnel(limits)
      whole = peer_with_tunnel(limits)
      bytes = C.bytes(data(10_000))
      queued_bytesizes = Array.new(20) do
        lone.connection.receive_lone_data_frame(bytes, 1).should_not be_nil
        receive_and_acknowledge(whole.connection, bytes)
        state_of(lone.connection).should eq state_of(whole.connection)
        queued = lone.connection.data_to_send
        queued.should eq whole.connection.data_to_send
        queued.size
      end
      queued_bytesizes.max.should be > 0
    end

    it_satisfies "H2-API-lone-data-frame", "leaves every other read to receive_data, changing nothing" do
      whole_frame = C.bytes(data(20))
      lone_path_takes?(Bytes.empty).should be_false
      lone_path_takes?(whole_frame[0, 9]).should be_false
      lone_path_takes?(whole_frame[0, 28]).should be_false
      lone_path_takes?(C.bytes(data(0))).should be_false
      lone_path_takes?(C.bytes(data(20), data(20))).should be_false
      lone_path_takes?(C.bytes(data(20, end_stream: true))).should be_false
      lone_path_takes?(C.bytes(data(20, padding: 3))).should be_false
      lone_path_takes?(C.bytes(data(20, stream_id: 3))).should be_false
      lone_path_takes?(C.bytes(H2::PingFrame.new(1_u64))).should be_false
      undefined_flag = whole_frame.dup
      undefined_flag[4] = 0x40_u8
      lone_path_takes?(undefined_flag).should be_false
    end

    it_satisfies "H2-API-lone-data-frame", "leaves DATA over a window or over SETTINGS_MAX_FRAME_SIZE to receive_data" do
      lone_path_takes?(C.bytes(data(1_001))).should be_false
      wide_streams = H2::ConnectionLimits.custom(initial_window_size: 1_000_000, connection_window_size: 65_535, allows_extended_connect: true)
      lone_path_takes?(C.bytes(data(16_385)), wide_streams).should be_false
      # SETTINGS_MAX_FRAME_SIZE itself, 16,384 (RFC 9113 section 4.2), is taken.
      lone_path_takes?(C.bytes(data(16_384)), wide_streams).should be_true
      # Unacknowledged bytes leave 1,535 of the connection's window.
      lone_path_takes?(C.bytes(data(1_536)), wide_streams) do |peer|
        4.times { peer.connection.receive_data(C.bytes(data(16_000))) }
      end.should be_false
      lone_path_takes?(C.bytes(data(1_535)), wide_streams) do |peer|
        4.times { peer.connection.receive_data(C.bytes(data(16_000))) }
      end.should be_true
    end

    it_satisfies "H2-API-lone-data-frame", "leaves a read after part of a frame, or inside a header block, to receive_data" do
      lone_path_takes?(C.bytes(data(20))) { |peer| peer.send_bytes(C.bytes(data(40))[0, 12]) }.should be_false
      lone_path_takes?(C.bytes(data(20))) { |peer| peer.send(peer.headers(3, end_headers: false)) }.should be_false
    end

    it_satisfies "H2-API-lone-data-frame", "takes none on a stream that is not the one used last, that ended, or that declared a content-length" do
      frame = C.bytes(data(4))
      lone_path_takes?(frame) { |peer| peer.request(3) }.should be_false
      lone_path_takes?(frame) { |peer| peer.send(data(1, end_stream: true)) }.should be_false
      lone_path_takes?(frame) { |peer| peer.connection.reset_stream(1) }.should be_false
      lone_path_takes?(frame) { |peer| peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel)) }.should be_false
      upload = Peer.new
      upload.request(1, C.request(method: "POST") << C.header("content-length", "3"), end_stream: false)
      upload.connection.receive_lone_data_frame(frame, 1).should be_nil
      C.answer_bytes(upload, frame).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-API-lone-data-frame", "takes none on a client before the response's headers" do
      client = Peer.new(H2::Role::Client)
      client.connection.send_headers(1, C.request, end_stream: false)
      frame = C.bytes(data(4))
      client.connection.receive_lone_data_frame(frame, 1).should be_nil
      client.send(client.headers(1, C.response, end_stream: false))
      client.connection.receive_lone_data_frame(frame, 1).should eq frame + H2::FRAME_HEADER_SIZE
    end

    it_satisfies "H2-API-lone-data-frame", "takes the stream's DATA through both phases of a drain, and none once the connection ended" do
      frame = C.bytes(data(4))
      lone_path_takes?(frame) { |peer| peer.connection.end_stream(1) }.should be_true
      lone_path_takes?(frame, &.connection.close).should be_true
      lone_path_takes?(frame) { |peer| 2.times { peer.connection.close } }.should be_true
      lone_path_takes?(frame) { |peer| peer.send(H2::GoawayFrame.new(0_u32, H2::ErrorCode::NoError)) }.should be_true
      lone_path_takes?(frame, &.connection.close(H2::ErrorCode::InternalError)).should be_false
    end

    it_satisfies "H2-API-lone-data-frame", "gives the state, events and bytes of receive_data over random reads" do
      random = Random.new(8441_7)
      list_of_lone_reads = [] of Bytes
      count_of_other_reads = 0
      count_of_ended_connections = 0
      400.times do
        lone = peer_with_tunnel
        whole = peer_with_tunnel
        next_stream_id = 3
        60.times do
          # One frame a read, mostly; else a read of two, or one cut in two.
          bytes = random_frame(random, lone, next_stream_id)
          next_stream_id += 2 if bytes[3]? == H2::FrameType::Headers.value
          list_of_reads = [bytes]
          case random.rand(12)
          when 0 then list_of_reads = [Slice.join({bytes, C.bytes(data(random.rand(1..60)))})]
          when 1
            cut = random.rand(bytes.size)
            list_of_reads = [bytes[0, cut], bytes + cut]
          when 2
            now = Time::Span.new(seconds: random.rand(100))
            lone.connection.tick(now)
            whole.connection.tick(now)
          when 3
            next unless random.rand(10) == 0
            lone.connection.close
            whole.connection.close
          end
          list_of_reads.each do |read|
            count_before = list_of_lone_reads.size
            receive_lone_first(lone.connection, read, list_of_lone_reads).should eq receive_and_acknowledge(whole.connection, read)
            count_of_other_reads += 1 if list_of_lone_reads.size == count_before
            state_of(lone.connection).should eq state_of(whole.connection)
          end
          lone.connection.data_to_send.should eq whole.connection.data_to_send if random.next_bool
        end
        lone.connection.data_to_send.should eq whole.connection.data_to_send
        count_of_ended_connections += 1 if lone.connection.@terminated
      end
      # Both paths, and both endings, are exercised.
      list_of_lone_reads.size.should be > 2_000
      count_of_other_reads.should be > 2_000
      count_of_ended_connections.should be > 20
      count_of_ended_connections.should be < 380
    end
  end
end

describe Mica::HTTP2::FrameParser do
  describe "#skip_lone_data_frame" do
    it_satisfies "H2-API-lone-data-frame", "skips nothing before the preface, inside feed_in_place or after a failure" do
      frame = C.bytes(data(4))
      H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: true).skip_lone_data_frame(frame, 1).should be_false
      parser = H2::FrameParser.new(limits: H2::FrameLimits::PUBLIC_SERVER, expect_preface: false)
      parser.skip_lone_data_frame(frame, 1).should be_true
      parser.feed_in_place(Bytes.empty) { parser.skip_lone_data_frame(frame, 1).should be_false }
      parser.skip_lone_data_frame(frame, 1).should be_true
      # SETTINGS on a stream is a connection error, which sticks.
      parser.feed_in_place(Bytes[0, 0, 0, 4, 0, 0, 0, 0, 1]) { expect_raises(H2::FrameError) { parser.next_frame } }
      parser.skip_lone_data_frame(frame, 1).should be_false
    end
  end
end
