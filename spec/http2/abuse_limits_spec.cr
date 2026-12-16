require "./connection_support"

# Boundary tables for the abuse limits of RFC 9113 section 10.5 (and the
# field block limits of 10.5.1) and for SETTINGS_MAX_FRAME_SIZE (section
# 4.2): each limit's own value accepted, one past it refused with the error
# the code raises, and each constructor's range at both ends.

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer
private alias S = HTTP2Spec

private def limits(**options) : H2::ConnectionLimits
  H2::ConnectionLimits.custom(**options)
end

# A peer past the handshake whose abuse counters start from zero: `tick`
# closes the window the handshake's SETTINGS frames were counted in.
private def fresh_window_peer(limits : H2::ConnectionLimits) : Peer
  peer = Peer.new(limits: limits)
  peer.connection.tick(0.seconds)
  peer.connection.tick(limits.abuse_window)
  peer.frames
  peer
end

# HEADERS then RST_STREAM(CANCEL) on a new stream (Rapid Reset).
private def rapid_reset(peer : Peer, stream_id : Int32) : Nil
  peer.send(peer.headers(stream_id, end_stream: false), H2::RstStreamFrame.new(stream_id.to_u32, H2::ErrorCode::Cancel))
end

private def terminations(peer : Peer) : Array(H2::ConnectionTerminated)
  C.of_type(peer.list_of_events, H2::ConnectionTerminated)
end

private def expect_alive(peer : Peer) : Nil
  terminations(peer).should be_empty
  peer.connection.closed?.should be_false
end

# Checks that the connection ended itself with GOAWAY *code* and debug data
# matching *detail*.
private def expect_connection_error(peer : Peer, code : H2::ErrorCode, detail : Regex) : Nil
  event = terminations(peer).first
  event.remote?.should be_false
  event.error_code.should eq code
  String.new(event.additional_data).should match detail
  goaway = C.goaway(peer.frames).should_not be_nil
  goaway.error_code.should eq code
  String.new(goaway.debug_data).should match detail
end

private def expect_frame_limit_error(bytes : Bytes, limits : H2::FrameLimits, limit : String, detail : String) : Nil
  error = expect_raises(H2::FrameLimitError) { S.frames(bytes, limits) }
  error.detail.should eq detail
  error.limit.should eq limit
  error.error_code.should eq H2::ErrorCode::EnhanceYourCalm
  error.connection_error?.should be_true
end

# HEADERS (type 1) and CONTINUATION (type 9) frames on stream 1.
private def headers_frame(block : Bytes, end_headers : Bool) : Bytes
  S.raw(1, end_headers ? 0x4 : 0x0, 1_u32, block)
end

private def continuation_frame(block : Bytes, end_headers : Bool) : Bytes
  S.raw(9, end_headers ? 0x4 : 0x0, 1_u32, block)
end

# A header block: HEADERS with *first*, then one CONTINUATION per entry of
# *rest*, END_HEADERS on the last frame when *complete*.
private def header_block(first : Bytes, rest : Array(Bytes), complete : Bool = true) : Bytes
  io = IO::Memory.new
  io.write(headers_frame(first, complete && rest.empty?))
  rest.each_with_index { |block, index| io.write(continuation_frame(block, complete && index == rest.size - 1)) }
  io.to_slice
end

# A request whose header list is exactly *list_bytes* bytes as RFC 9113
# counts them (name and value bytes plus 32 per field).
private def request_of_list_bytes(list_bytes : Int32) : Array(Mica::HPACK::Header)
  list_of_headers = C.request
  used = list_of_headers.sum { |header| header.name.bytesize + header.value.bytesize + 32 }
  list_of_headers << C.header("x", "a" * (list_bytes - used - 1 - 32))
  list_of_headers
end

private def setting_frame(id : Int32, value : UInt32) : H2::Frame
  H2::SettingsFrame.new([H2::Setting.new(H2::SettingId.from_value(id), value)])
end

describe "Mica::HTTP2 abuse limits (RFC 9113 10.5)" do
  describe "ConnectionLimits#max_resets_per_window" do
    it_satisfies "H2-ATTACK-rapid-reset", "accepts max_resets_per_window resets and ends the connection at one more" do
      peer = fresh_window_peer(limits(max_resets_per_window: 5, reset_ratio_floor: 1_000))
      5.times { |index| rapid_reset(peer, 1 + 2 * index) }
      expect_alive(peer)
      rapid_reset(peer, 11)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 5 stream resets in a window\z/)

      # The smallest limit, 0: the first reset ends the connection.
      peer = fresh_window_peer(limits(max_resets_per_window: 0, reset_ratio_floor: 1_000))
      rapid_reset(peer, 1)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 0 stream resets in a window\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_resets_per_window from 0 to Int32::MAX" do
      limits(max_resets_per_window: 0).max_resets_per_window.should eq 0
      limits(max_resets_per_window: Int32::MAX).max_resets_per_window.should eq Int32::MAX
      expect_raises(ArgumentError, "max_resets_per_window must not be negative") { limits(max_resets_per_window: -1) }
    end
  end

  describe "ConnectionLimits#reset_ratio_floor" do
    it_satisfies "H2-ATTACK-rapid-reset", "allows reset_ratio_floor resets at any ratio, then at most half the streams opened" do
      options = {reset_ratio_floor: 4, max_resets_per_window: 1_000, max_concurrent_streams: 1_000}
      # At the floor every stream may be reset; one more reset of its own
      # stream is more than half.
      peer = fresh_window_peer(limits(**options))
      4.times { |index| rapid_reset(peer, 1 + 2 * index) }
      expect_alive(peer)
      rapid_reset(peer, 9)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm,
        /\A5 stream resets for 5 streams opened in a window\z/)

      # Past the floor, exactly half the streams opened is accepted ...
      peer = fresh_window_peer(limits(**options))
      5.times { |index| peer.request(1 + 2 * index) }
      5.times { |index| rapid_reset(peer, 11 + 2 * index) }
      expect_alive(peer)
      # ... and one reset more than half is not.
      rapid_reset(peer, 21)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm,
        /\A6 stream resets for 11 streams opened in a window\z/)

      # The smallest floor, 0: a reset of half the streams passes, of more
      # than half it does not.
      peer = fresh_window_peer(limits(**options.merge(reset_ratio_floor: 0)))
      peer.request(1)
      rapid_reset(peer, 3)
      expect_alive(peer)
      rapid_reset(peer, 5)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm,
        /\A2 stream resets for 3 streams opened in a window\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes reset_ratio_floor from 0 to Int32::MAX" do
      limits(reset_ratio_floor: 0).reset_ratio_floor.should eq 0
      limits(reset_ratio_floor: Int32::MAX).reset_ratio_floor.should eq Int32::MAX
      expect_raises(ArgumentError, "reset_ratio_floor must not be negative") { limits(reset_ratio_floor: -1) }
    end
  end

  describe "ConnectionLimits#max_control_frames_per_window" do
    it_satisfies "H2-ATTACK-control-flood", "accepts max_control_frames_per_window control frames and ends the connection at one more" do
      peer = fresh_window_peer(limits(max_control_frames_per_window: 5))
      5.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      expect_alive(peer)
      peer.send(H2::PingFrame.new(5_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 5 control frames in a window\z/)

      # PUBLIC_SERVER's 1,000, counted from a fresh window.
      peer = fresh_window_peer(H2::ConnectionLimits::PUBLIC_SERVER)
      1_000.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      expect_alive(peer)
      peer.send(H2::PingFrame.new(1_000_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 1000 control frames in a window\z/)

      # The smallest limit, 0: the peer's first SETTINGS ends the connection.
      peer = Peer.new(limits: limits(max_control_frames_per_window: 0), handshake: false)
      peer.send_bytes(H2::PREFACE)
      peer.send(H2::SettingsFrame.new)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 0 control frames in a window\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_control_frames_per_window from 0 to Int32::MAX" do
      limits(max_control_frames_per_window: 0).max_control_frames_per_window.should eq 0
      limits(max_control_frames_per_window: Int32::MAX).max_control_frames_per_window.should eq Int32::MAX
      expect_raises(ArgumentError, "max_control_frames_per_window must not be negative") do
        limits(max_control_frames_per_window: -1)
      end
    end
  end

  describe "ConnectionLimits#max_streams_per_connection" do
    it_satisfies "H2-ATTACK-stream-lifetime", "serves max_streams_per_connection streams, names the last in a graceful GOAWAY, and ignores one more" do
      peer = Peer.new(limits: limits(max_streams_per_connection: 2))
      C.names(peer.request(1)).should eq ["RequestReceived", "StreamEnded"]
      peer.frames.should be_empty
      C.names(peer.request(3)).should eq ["RequestReceived", "StreamEnded"]
      peer.frames.should eq [H2::GoawayFrame.new(3_u32, H2::ErrorCode::NoError)] of H2::Frame
      peer.request(5).should be_empty
      peer.frames.should be_empty
      expect_alive(peer)

      # The smallest limit, 1: the first stream is also the last.
      peer = Peer.new(limits: limits(max_streams_per_connection: 1))
      C.names(peer.request(1)).should eq ["RequestReceived", "StreamEnded"]
      peer.frames.should eq [H2::GoawayFrame.new(1_u32, H2::ErrorCode::NoError)] of H2::Frame
      peer.request(3).should be_empty
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_streams_per_connection from 1 to Int32::MAX" do
      limits(max_streams_per_connection: 1).max_streams_per_connection.should eq 1
      limits(max_streams_per_connection: Int32::MAX).max_streams_per_connection.should eq Int32::MAX
      expect_raises(ArgumentError, "max_streams_per_connection must be positive") do
        limits(max_streams_per_connection: 0)
      end
    end
  end

  describe "ConnectionLimits#max_outbound_queue_bytes" do
    it_satisfies "H2-ATTACK-outbound-queue", "accepts answers up to max_outbound_queue_bytes and ends the connection at one more" do
      # Each PING acknowledgment is 17 bytes: three fill 51 exactly.
      peer = fresh_window_peer(limits(max_outbound_queue_bytes: 51))
      3.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      expect_alive(peer)
      peer.connection.outbound_bytes.should eq 51
      peer.send(H2::PingFrame.new(3_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AThe peer left 68 bytes of answers unread\z/)

      # The smallest limit, 1: the 9-byte acknowledgment of the peer's
      # first SETTINGS is already past it.
      peer = Peer.new(limits: limits(max_outbound_queue_bytes: 1), handshake: false)
      peer.send_bytes(H2::PREFACE)
      peer.send(H2::SettingsFrame.new)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AThe peer left 9 bytes of answers unread\z/)
    end

    it_satisfies "H2-ATTACK-outbound-queue", "lets send_data queue only the room left under a max_outbound_queue_bytes of 1" do
      # A client may queue its request before the server's SETTINGS arrive
      # (a server at this limit cannot acknowledge the peer's SETTINGS).
      client = Peer.new(role: H2::Role::Client, limits: limits(max_outbound_queue_bytes: 1), handshake: false)
      client.connection.send_headers(1, C.request("/", "POST"))
      client.frames
      client.connection.send_data(1, Bytes.new(5)).should eq 1
      client.connection.send_data(1, Bytes.new(5)).should eq 0
      client.frames.should eq [H2::DataFrame.new(1_u32, Bytes.new(1))] of H2::Frame
      client.connection.send_data(1, Bytes.new(5)).should eq 1
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_outbound_queue_bytes from 1 to Int32::MAX" do
      limits(max_outbound_queue_bytes: 1).max_outbound_queue_bytes.should eq 1
      limits(max_outbound_queue_bytes: Int32::MAX).max_outbound_queue_bytes.should eq Int32::MAX
      expect_raises(ArgumentError, "max_outbound_queue_bytes must be positive") { limits(max_outbound_queue_bytes: 0) }
    end
  end

  describe "ConnectionLimits#connection_window_size (RFC 9113 6.9.1)" do
    context "at the boundary: 65,535 and 2^31-1" do
      it_satisfies "H2-9113-6.9-flow-data", "raises the window by nothing at 65,535 and to 2^31-1 at 2^31-1, and takes a full window" do
        peer = Peer.new(limits: limits(connection_window_size: 65_535), handshake: false)
        peer.send_bytes(H2::PREFACE)
        peer.frames.map(&.class).should eq [H2::SettingsFrame]
        peer.connection.connection_receive_window.should eq 65_535

        peer = Peer.new(limits: limits(connection_window_size: Int32::MAX), handshake: false)
        peer.send_bytes(H2::PREFACE)
        peer.frames.select(H2::WindowUpdateFrame).should eq [H2::WindowUpdateFrame.new(0_u32, 2_147_418_112_u32)]
        peer.connection.connection_receive_window.should eq 2_147_483_647

        # A window of 65,535 takes 65,535 DATA bytes.
        peer = Peer.new(limits: limits(connection_window_size: 65_535))
        peer.request(1, end_stream: false)
        3.times { peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384))) }
        peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_383)))
        peer.connection.connection_receive_window.should eq 0
        expect_alive(peer)
      end
    end

    context "just past the boundary: one byte over a full window, and 65,534" do
      it_satisfies "H2-9113-6.9-flow-data", "ends the connection at one byte over the window, and refuses a window of 65,534" do
        peer = Peer.new(limits: limits(connection_window_size: 65_535))
        peer.request(1, end_stream: false)
        peer.request(3, end_stream: false)
        3.times { peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384))) }
        peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_383)))
        peer.frames
        peer.send(H2::DataFrame.new(3_u32, Bytes.new(1)))
        expect_connection_error(peer, H2::ErrorCode::FlowControlError, /\ADATA of 1 bytes is over the connection window \(0\)\z/)

        limits(connection_window_size: 65_535).connection_window_size.should eq 65_535
        limits(connection_window_size: Int32::MAX).connection_window_size.should eq Int32::MAX
        expect_raises(ArgumentError, "connection_window_size must be at least 65535") do
          limits(connection_window_size: 65_534)
        end
      end
    end
  end

  describe "ConnectionLimits#initial_window_size (RFC 9113 6.9.2)" do
    context "at the boundary: 0, and a full window of 65,535" do
      it_satisfies "H2-9113-6.9-flow-data", "takes an empty DATA frame at 0 and 65,535 bytes at 65,535" do
        peer = Peer.new(limits: limits(initial_window_size: 0))
        peer.request(1, end_stream: false)
        C.names(peer.send(H2::DataFrame.new(1_u32, Bytes.empty))).should eq ["DataReceived"]
        peer.connection.stream_receive_window(1).should eq 0
        C.resets(peer.frames).should be_empty

        peer = Peer.new(limits: limits(initial_window_size: 65_535))
        peer.request(1, end_stream: false)
        3.times { peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384))) }
        peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_383)))
        peer.connection.stream_receive_window(1).should eq 0
        C.resets(peer.frames).should be_empty

        # The largest value is advertised as it is.
        peer = Peer.new(limits: limits(initial_window_size: Int32::MAX), handshake: false)
        peer.send_bytes(H2::PREFACE)
        peer.frames.first.as(H2::SettingsFrame).list_of_settings
          .should contain(H2::Setting.new(H2::SettingId::InitialWindowSize, 2_147_483_647_u32))
      end
    end

    context "just past the boundary: one DATA byte over each window, and -1" do
      it_satisfies "H2-9113-6.9-flow-data", "resets the stream with FLOW_CONTROL_ERROR at one byte over, and refuses -1" do
        peer = Peer.new(limits: limits(initial_window_size: 0))
        peer.request(1, end_stream: false)
        C.answer(peer, H2::DataFrame.new(1_u32, Bytes.new(1))).should eq "stream 1 FlowControlError"
        expect_alive(peer)

        peer = Peer.new(limits: limits(initial_window_size: 65_535))
        peer.request(1, end_stream: false)
        3.times { peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384))) }
        peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_383)))
        peer.frames
        C.answer(peer, H2::DataFrame.new(1_u32, Bytes.new(1))).should eq "stream 1 FlowControlError"
        expect_alive(peer)

        limits(initial_window_size: 0).initial_window_size.should eq 0
        limits(initial_window_size: Int32::MAX).initial_window_size.should eq Int32::MAX
        expect_raises(ArgumentError, "initial_window_size must not be negative") { limits(initial_window_size: -1) }
      end
    end
  end

  describe "ConnectionLimits#abuse_window" do
    it_satisfies "H2-ATTACK-rapid-reset", "keeps one window until abuse_window of tick time has passed, and starts a new one at it" do
      window_limits = limits(max_control_frames_per_window: 2, abuse_window: 10.seconds)
      # A tick 1 nanosecond short of the window keeps the count.
      peer = fresh_window_peer(window_limits)
      2.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      peer.connection.tick(20.seconds - 1.nanosecond)
      expect_alive(peer)
      peer.send(H2::PingFrame.new(2_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 2 control frames in a window\z/)

      # A tick exactly abuse_window after the window started begins a new one.
      peer = fresh_window_peer(window_limits)
      2.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      peer.connection.tick(20.seconds)
      2.times { |index| peer.send(H2::PingFrame.new((2 + index).to_u64)) }
      expect_alive(peer)
    end

    it_satisfies "H2-ATTACK-rapid-reset", "starts a new window per nanosecond of tick time when abuse_window is 1 nanosecond" do
      window_limits = limits(abuse_window: 1.nanosecond, max_resets_per_window: 1, reset_ratio_floor: 1_000)
      # One reset per window, in two windows 1 ns apart.
      peer = fresh_window_peer(window_limits)
      rapid_reset(peer, 1)
      peer.connection.tick(2.nanoseconds)
      rapid_reset(peer, 3)
      expect_alive(peer)
      # Without the tick both fall in one window.
      peer = fresh_window_peer(window_limits)
      rapid_reset(peer, 1)
      rapid_reset(peer, 3)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 1 stream resets in a window\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes a positive abuse_window, from 1 nanosecond to Time::Span::MAX" do
      limits(abuse_window: 1.nanosecond).abuse_window.should eq 1.nanosecond
      limits(abuse_window: Time::Span::MAX).abuse_window.should eq Time::Span::MAX
      expect_raises(ArgumentError, "abuse_window must be positive") { limits(abuse_window: 0.seconds) }
      expect_raises(ArgumentError, "abuse_window must be positive") { limits(abuse_window: -1.nanosecond) }
    end
  end

  describe "ConnectionLimits#abuse_window_frames" do
    it_satisfies "H2-ATTACK-rapid-reset", "holds abuse_window_frames received frames per window until tick is first called" do
      window_limits = limits(abuse_window_frames: 4, max_control_frames_per_window: 3)
      # The handshake's two SETTINGS frames and two requests fill the first
      # window; the next four frames make the second.
      peer = Peer.new(limits: window_limits)
      peer.request(1)
      peer.request(3)
      3.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      expect_alive(peer)
      # The fourth control frame of the second window passes its limit.
      peer.send(H2::PingFrame.new(3_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 3 control frames in a window\z/)

      # The fourth frame still belongs to the first window: with three
      # control frames before it, a PING there passes the limit.
      peer = Peer.new(limits: window_limits)
      peer.send(H2::PingFrame.new(0_u64))
      expect_alive(peer)
      peer.send(H2::PingFrame.new(1_u64))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 3 control frames in a window\z/)

      # The fifth frame starts the second window.
      peer = Peer.new(limits: window_limits)
      peer.send(H2::PingFrame.new(0_u64))
      peer.request(1)
      peer.send(H2::PingFrame.new(1_u64))
      expect_alive(peer)
    end

    it_satisfies "H2-ATTACK-rapid-reset", "starts a new window at every frame when abuse_window_frames is 1" do
      # One control frame per window is allowed, and each frame is a window.
      peer = Peer.new(limits: limits(abuse_window_frames: 1, max_control_frames_per_window: 1))
      1_000.times { |index| peer.send(H2::PingFrame.new(index.to_u64)) }
      expect_alive(peer)

      # With no control frames allowed, the peer's first SETTINGS still passes it.
      peer = Peer.new(limits: limits(abuse_window_frames: 1, max_control_frames_per_window: 0), handshake: false)
      peer.send_bytes(H2::PREFACE)
      peer.send(H2::SettingsFrame.new)
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm, /\AMore than 0 control frames in a window\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes abuse_window_frames from 1 to Int32::MAX" do
      limits(abuse_window_frames: 1).abuse_window_frames.should eq 1
      limits(abuse_window_frames: Int32::MAX).abuse_window_frames.should eq Int32::MAX
      expect_raises(ArgumentError, "abuse_window_frames must be positive") { limits(abuse_window_frames: 0) }
    end
  end

  describe "ConnectionLimits#max_header_list_bytes" do
    it_satisfies "H2-LIMIT-header-list", "advertises max_header_list_bytes, accepts a list of exactly that size, and answers one byte more with 431" do
      peer = Peer.new(limits: limits(max_header_list_bytes: 1_000), handshake: false)
      settings = C.frames_of(peer.connection.data_to_send).first.as(H2::SettingsFrame)
      settings.list_of_settings.should contain(H2::Setting.new(H2::SettingId::MaxHeaderListSize, 1_000_u32))

      peer = Peer.new(limits: limits(max_header_list_bytes: 1_000))
      events = peer.request(1, request_of_list_bytes(1_000))
      C.names(events).should eq ["RequestReceived", "StreamEnded"]
      events.first.as(H2::RequestReceived).headers.size.should eq 5
      events = peer.request(3, request_of_list_bytes(1_001))
      C.names(events).should eq ["StreamReset"]
      events.first.as(H2::StreamReset).error_code.should eq H2::ErrorCode::NoError
      peer.header_blocks(peer.frames).should eq [[C.header(":status", "431")]]
      expect_alive(peer)
      # The decoder's table stayed in step: the next request decodes.
      C.names(peer.request(5)).should eq ["RequestReceived", "StreamEnded"]

      # At PUBLIC_SERVER's 16,384 (equal to its HPACK limit).
      peer = Peer.new
      C.names(peer.request(1, request_of_list_bytes(16_384))).should eq ["RequestReceived", "StreamEnded"]
      C.names(peer.request(3, request_of_list_bytes(16_385))).should eq ["StreamReset"]
      peer.header_blocks(peer.frames).last.should eq [C.header(":status", "431")]
    end

    it_satisfies "H2-LIMIT-header-list", "enforces max_header_list_bytes at 0 and at one under the HPACK limit, and advertises each" do
      # The smallest, 0: advertised as 0, and the first request is answered 431.
      peer = Peer.new(limits: limits(max_header_list_bytes: 0), handshake: false)
      settings = C.frames_of(peer.connection.data_to_send).first.as(H2::SettingsFrame)
      settings.list_of_settings.should contain(H2::Setting.new(H2::SettingId::MaxHeaderListSize, 0_u32))
      peer = Peer.new(limits: limits(max_header_list_bytes: 0))
      C.names(peer.request(1)).should eq ["StreamReset"]
      peer.header_blocks(peer.frames).should eq [[C.header(":status", "431")]]
      expect_alive(peer)

      # 16,383, the largest below PUBLIC_SERVER's HPACK limit of 16,384.
      peer = Peer.new(limits: limits(max_header_list_bytes: 16_383))
      C.names(peer.request(1, request_of_list_bytes(16_383))).should eq ["RequestReceived", "StreamEnded"]
      C.names(peer.request(3, request_of_list_bytes(16_384))).should eq ["StreamReset"]
      peer.header_blocks(peer.frames).should eq [[C.header(":status", "431")]]

      # PUBLIC_SERVER advertises its 16,384.
      peer = Peer.new(handshake: false)
      settings = C.frames_of(peer.connection.data_to_send).first.as(H2::SettingsFrame)
      settings.list_of_settings.should contain(H2::Setting.new(H2::SettingId::MaxHeaderListSize, 16_384_u32))
    end

    it_satisfies "H2-LIMIT-header-list", "resets a response whose list passes a client's advertised max_header_list_bytes" do
      client_limits = limits(max_header_list_bytes: 1_000)
      response = ->(list_bytes : Int32) do
        [C.header(":status", "200"), C.header("x", "a" * (list_bytes - 42 - 1 - 32))]
      end
      client = Peer.new(role: H2::Role::Client, limits: client_limits)
      client.connection.send_headers(1, C.request, end_stream: true)
      events = client.send(H2::HeadersFrame.new(1_u32, client.block(response.call(1_000)), end_stream: true))
      C.names(events).should eq ["ResponseReceived", "StreamEnded"]

      client = Peer.new(role: H2::Role::Client, limits: client_limits)
      client.connection.send_headers(1, C.request, end_stream: true)
      events = client.send(H2::HeadersFrame.new(1_u32, client.block(response.call(1_001)), end_stream: true))
      C.names(events).should eq ["StreamReset"]
      events.first.as(H2::StreamReset).error_code.should eq H2::ErrorCode::EnhanceYourCalm
      expect_alive(client)
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_header_list_bytes from 0 to hpack_limits.max_header_list_bytes" do
      limits(max_header_list_bytes: 0).max_header_list_bytes.should eq 0
      limits(max_header_list_bytes: 16_384).max_header_list_bytes.should eq 16_384
      expect_raises(ArgumentError, "max_header_list_bytes must be between 0 and hpack_limits.max_header_list_bytes (16384)") do
        limits(max_header_list_bytes: -1)
      end
      expect_raises(ArgumentError, "max_header_list_bytes must be between 0 and hpack_limits.max_header_list_bytes (16384)") do
        limits(max_header_list_bytes: 16_385)
      end
    end
  end

  describe "FrameLimits#max_continuation_frames" do
    it_satisfies "H2-LIMIT-header-block", "accepts max_continuation_frames CONTINUATION frames per block and raises at one more" do
      frame_limits = H2::FrameLimits.custom(max_continuation_frames: 3)
      one = Bytes[0x82]
      S.frames(header_block(one, [one, one, one]), frame_limits).size.should eq 4
      expect_frame_limit_error(header_block(one, [one, one, one, one], complete: false), frame_limits,
        "max_continuation_frames", "Header block has more than 3 CONTINUATION frames")

      # The smallest limit, 0: a block must fit in its HEADERS frame.
      frame_limits = H2::FrameLimits.custom(max_continuation_frames: 0)
      S.frames(header_block(one, [] of Bytes), frame_limits).size.should eq 1
      expect_frame_limit_error(header_block(one, [one]), frame_limits,
        "max_continuation_frames", "Header block has more than 0 CONTINUATION frames")
    end

    it_satisfies "H2-ATTACK-continuation-flood", "takes PUBLIC_SERVER's 16 CONTINUATION frames per request and ends the connection at the 17th" do
      peer = Peer.new
      block = peer.block(C.request)
      list_of_frames = [H2::HeadersFrame.new(1_u32, block, end_stream: true, end_headers: false).as(H2::Frame)]
      15.times { list_of_frames << H2::ContinuationFrame.new(1_u32, Bytes.empty, end_headers: false) }
      list_of_frames << H2::ContinuationFrame.new(1_u32, Bytes.empty, end_headers: true)
      C.names(list_of_frames.flat_map { |frame| peer.send(frame) }).should eq ["RequestReceived", "StreamEnded"]

      peer = Peer.new
      peer.send(H2::HeadersFrame.new(1_u32, peer.block(C.request), end_headers: false))
      17.times { peer.send(H2::ContinuationFrame.new(1_u32, Bytes.empty, end_headers: false)) }
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm,
        /\AHeader block has more than 16 CONTINUATION frames\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_continuation_frames from 0 to Int32::MAX" do
      H2::FrameLimits.custom(max_continuation_frames: 0).max_continuation_frames.should eq 0
      H2::FrameLimits.custom(max_continuation_frames: Int32::MAX).max_continuation_frames.should eq Int32::MAX
      expect_raises(ArgumentError, "max_continuation_frames must not be negative") do
        H2::FrameLimits.custom(max_continuation_frames: -1)
      end
    end
  end

  describe "FrameLimits#max_header_block_bytes" do
    it_satisfies "H2-LIMIT-header-block", "accepts a header block of max_header_block_bytes and raises at one byte more" do
      frame_limits = H2::FrameLimits.custom(max_header_block_bytes: 100)
      S.frames(header_block(Bytes.new(100), [] of Bytes), frame_limits).size.should eq 1
      expect_frame_limit_error(header_block(Bytes.new(101), [] of Bytes), frame_limits, "max_header_block_bytes",
        "Header block of 101 bytes so far is over max_header_block_bytes (100)")
      # Counted across CONTINUATION frames.
      S.frames(header_block(Bytes.new(60), [Bytes.new(40)]), frame_limits).size.should eq 2
      expect_frame_limit_error(header_block(Bytes.new(60), [Bytes.new(41)]), frame_limits, "max_header_block_bytes",
        "Header block of 101 bytes so far is over max_header_block_bytes (100)")

      # The smallest limit, 0: only an empty block.
      frame_limits = H2::FrameLimits.custom(max_header_block_bytes: 0)
      S.frames(header_block(Bytes.empty, [Bytes.empty]), frame_limits).size.should eq 2
      expect_frame_limit_error(header_block(Bytes.empty, [Bytes.new(1)]), frame_limits, "max_header_block_bytes",
        "Header block of 1 bytes so far is over max_header_block_bytes (0)")
    end

    it_satisfies "H2-ATTACK-continuation-flood", "ends the connection at one byte past PUBLIC_SERVER's 32,768-byte header block" do
      peer = Peer.new
      peer.send(H2::HeadersFrame.new(1_u32, Bytes.new(16_384, 0x82_u8), end_headers: false),
        H2::ContinuationFrame.new(1_u32, Bytes.new(16_384, 0x82_u8), end_headers: false))
      expect_alive(peer)
      peer.send(H2::ContinuationFrame.new(1_u32, Bytes[0x82], end_headers: true))
      expect_connection_error(peer, H2::ErrorCode::EnhanceYourCalm,
        /\AHeader block of 32769 bytes so far is over max_header_block_bytes \(32768\)\z/)
    end

    it_satisfies "H2-LIMIT-ranges", "takes max_header_block_bytes from 0 to Int32::MAX" do
      H2::FrameLimits.custom(max_header_block_bytes: 0).max_header_block_bytes.should eq 0
      H2::FrameLimits.custom(max_header_block_bytes: Int32::MAX).max_header_block_bytes.should eq Int32::MAX
      expect_raises(ArgumentError, "max_header_block_bytes must not be negative") do
        H2::FrameLimits.custom(max_header_block_bytes: -1)
      end
    end
  end

  describe "SETTINGS_MAX_FRAME_SIZE (RFC 9113 4.2)" do
    it_satisfies "H2-9113-4.2-frame-size", "accepts a frame of exactly max_frame_size and refuses one byte more with FRAME_SIZE_ERROR" do
      S.frames(S.raw(0, 0, 1_u32, Bytes.new(16_384))).size.should eq 1
      error = expect_raises(H2::FrameError) { S.frames(S.raw(0, 0, 1_u32, Bytes.new(16_385))) }
      error.detail.should eq "Frame of 16385 bytes is over SETTINGS_MAX_FRAME_SIZE (16384)"
      error.error_code.should eq H2::ErrorCode::FrameSizeError
      error.connection_error?.should be_true

      # The largest, 16,777,215 bytes, the most a frame header can say.
      largest = H2::FrameLimits.custom(max_frame_size: H2::LARGEST_MAX_FRAME_SIZE)
      S.frames(S.raw(0, 0, 1_u32, Bytes.new(H2::LARGEST_MAX_FRAME_SIZE)), largest).size.should eq 1

      # At the connection: GOAWAY with FRAME_SIZE_ERROR.
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send_bytes(S.raw(0, 0, 1_u32, Bytes.new(16_384)))
      expect_alive(peer)
      peer.send_bytes(S.raw(0, 0, 1_u32, Bytes.new(16_385)))
      expect_connection_error(peer, H2::ErrorCode::FrameSizeError,
        /\AFrame of 16385 bytes is over SETTINGS_MAX_FRAME_SIZE \(16384\)\z/)
    end

    it_satisfies "H2-9113-6.5.2-settings-values", "takes a peer's SETTINGS_MAX_FRAME_SIZE from 16,384 to 16,777,215 and ends the connection outside it" do
      {16_384_u32, 16_777_215_u32}.each do |value|
        peer = Peer.new
        peer.send(setting_frame(5, value))
        expect_alive(peer)
        peer.connection.peer_max_frame_size.should eq value
      end
      {16_383_u32, 16_777_216_u32}.each do |value|
        peer = Peer.new
        peer.send_bytes(S.raw(4, 0, 0_u32, Bytes[0, 5] + S.u32(value)))
        expect_connection_error(peer, H2::ErrorCode::ProtocolError,
          /\ASETTINGS_MAX_FRAME_SIZE of #{value} is outside 16384 to 16777215\z/)
      end
    end

    it_satisfies "H2-9113-4.2-frame-size", "serializes a frame at the peer's maximum and refuses one byte more" do
      H2::DataFrame.new(1_u32, Bytes.new(16_384)).to_slice(max_frame_size: 16_384).size.should eq 16_393
      expect_raises(ArgumentError, "Data frame payload of 16385 bytes is over the maximum frame size 16384") do
        H2::DataFrame.new(1_u32, Bytes.new(16_385)).to_slice(max_frame_size: 16_384)
      end
    end

    it_satisfies "H2-LIMIT-ranges", "takes FrameLimits#max_frame_size from 16,384 to 16,777,215" do
      H2::FrameLimits.custom(max_frame_size: 16_384).max_frame_size.should eq 16_384
      H2::FrameLimits.custom(max_frame_size: 16_777_215).max_frame_size.should eq 16_777_215
      {16_383, 16_777_216}.each do |value|
        expect_raises(ArgumentError, "max_frame_size must be between 16384 and 16777215") do
          H2::FrameLimits.custom(max_frame_size: value)
        end
      end
    end
  end
end
