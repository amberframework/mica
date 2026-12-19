require "./connection_support"

private alias H2 = Mica::HTTP2
private alias C = ConnectionSpec
private alias Peer = ConnectionSpec::Peer
private alias S = HTTP2Spec

private def limits(**options) : H2::ConnectionLimits
  H2::ConnectionLimits.custom(**options)
end

# A server peer whose stream 1 is a request of *request* answered with a
# final response that declares content-length *declared*, its frames read.
private def server_declaring(declared : String, request : Array(Mica::HPACK::Header) = C.request,
                             status : String = "200") : Peer
  peer = Peer.new
  peer.request(1, request)
  peer.connection.send_headers(1, C.response(status) + [C.header("content-length", declared)])
  peer.frames
  peer
end

# The DATA payload bytes in *list_of_frames*.
private def data_bytes(list_of_frames : Array(H2::Frame)) : Int32
  list_of_frames.sum { |frame| frame.is_a?(H2::DataFrame) ? frame.data.size : 0 }
end

describe Mica::HTTP2::Connection do
  describe "#initialize" do
    it_satisfies "H2-CORE-6.5-settings", "queues SETTINGS at once, raises the connection window, and expects SETTINGS first" do
      connection = H2::Connection.new(H2::Role::Server, H2::ConnectionLimits::PUBLIC_SERVER)
      list_of_frames = C.frames_of(connection.data_to_send)
      settings = list_of_frames[0].as(H2::SettingsFrame)
      settings.list_of_settings.should eq [
        H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 100_u32),
        H2::Setting.new(H2::SettingId::MaxHeaderListSize, 16_384_u32),
      ]
      list_of_frames[1].should eq H2::WindowUpdateFrame.new(0_u32, (1_048_576 - 65_535).to_u32)
      connection.connection_receive_window.should eq 1_048_576
      connection.data_to_send.should eq Bytes.empty

      # The first frame after the preface must be SETTINGS (section 3.4).
      peer = Peer.new(handshake: false)
      peer.send_bytes(H2::PREFACE)
      C.answer(peer, H2::PingFrame.new(1_u64)).should eq "connection ProtocolError"
    end

    it_satisfies "H2-API-client", "as a client queues the preface, SETTINGS_ENABLE_PUSH 0 and the window update" do
      connection = H2::Connection.new(H2::Role::Client, H2::ConnectionLimits::CLIENT)
      bytes = connection.data_to_send
      bytes[0, 24].should eq H2::PREFACE
      list_of_frames = C.frames_of(bytes[24, bytes.size - 24])
      settings = list_of_frames[0].as(H2::SettingsFrame).list_of_settings
      settings.should contain H2::Setting.new(H2::SettingId::EnablePush, 0_u32)
      settings.should contain H2::Setting.new(H2::SettingId::InitialWindowSize, 1_048_576_u32)
    end
  end

  describe "stream states (RFC 9113 section 5.1)" do
    it_satisfies "H2-9113-5.1-states", "moves a stream from idle through open and half-closed to closed" do
      peer = Peer.new
      connection = peer.connection
      connection.stream_state(1).should eq H2::StreamState::Idle
      events = peer.request(1, end_stream: false)
      C.names(events).should eq ["RequestReceived"]
      connection.stream_state(1).should eq H2::StreamState::Open
      connection.open_stream_count.should eq 1
      events = peer.send(H2::DataFrame.new(1_u32, "body".to_slice, end_stream: true))
      C.names(events).should eq ["DataReceived", "StreamEnded"]
      connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote
      connection.send_headers(1, C.response)
      connection.send_data(1, "ok".to_slice, end_stream: true).should eq 2
      connection.stream_state(1).should eq H2::StreamState::Closed
      connection.open_stream_count.should eq 0

      # A request that ends with its headers is half-closed (remote) at once.
      events = peer.request(3)
      C.names(events).should eq ["RequestReceived", "StreamEnded"]
      events[0].as(H2::RequestReceived).end_stream?.should be_true
      connection.stream_state(3).should eq H2::StreamState::HalfClosedRemote
      # Our side ending first leaves it half-closed (local).
      peer.request(5, end_stream: false)
      connection.send_headers(5, C.response, end_stream: true)
      connection.stream_state(5).should eq H2::StreamState::HalfClosedLocal
      C.names(peer.send(H2::DataFrame.new(5_u32, Bytes.empty, end_stream: true))).should eq ["DataReceived", "StreamEnded"]
      connection.stream_state(5).should eq H2::StreamState::Closed
    end

    it_satisfies "H2-9113-5.1-idle-frames", "answers DATA, RST_STREAM and WINDOW_UPDATE on an idle stream with PROTOCOL_ERROR" do
      C.answer(Peer.new, H2::DataFrame.new(1_u32, "x".to_slice)).should eq "connection ProtocolError"
      C.answer(Peer.new, H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel)).should eq "connection ProtocolError"
      C.answer(Peer.new, H2::WindowUpdateFrame.new(1_u32, 1_u32)).should eq "connection ProtocolError"
      # PRIORITY on an idle stream is allowed and leaves it idle.
      peer = Peer.new
      C.answer(peer, H2::PriorityFrame.new(9_u32, H2::Priority.new(0_u32, 16_u8))).should eq "ok"
      peer.connection.stream_state(9).should eq H2::StreamState::Idle
    end

    it_satisfies "H2-9113-5.1-half-closed", "answers DATA and HEADERS on a half-closed (remote) stream with STREAM_CLOSED" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, H2::DataFrame.new(1_u32, "x".to_slice)).should eq "stream 1 StreamClosed"
      peer = Peer.new
      peer.request(1)
      C.answer(peer, peer.headers(1, [C.header("x-trailer", "1")])).should eq "stream 1 StreamClosed"
      # WINDOW_UPDATE, PRIORITY and RST_STREAM stay allowed.
      peer = Peer.new
      peer.request(1)
      C.answer(peer, H2::WindowUpdateFrame.new(1_u32, 10_u32), H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 1_u8)))
        .should eq "ok"
      events = peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      reset = C.of_type(events, H2::StreamReset).first
      reset.remote?.should be_true
      reset.error_code.should eq H2::ErrorCode::Cancel
    end

    it_satisfies "H2-9113-5.1-closed", "never reopens a closed stream and answers late frames as its closing requires" do
      # Closed by END_STREAM both ways: HEADERS is a connection error.
      peer = Peer.new
      peer.request(1)
      peer.connection.send_headers(1, C.response, end_stream: true)
      peer.frames
      C.answer(peer, peer.headers(1)).should eq "connection StreamClosed"
      peer = Peer.new
      peer.request(1)
      peer.connection.send_headers(1, C.response, end_stream: true)
      peer.frames
      C.answer(peer, H2::DataFrame.new(1_u32, "x".to_slice)).should eq "stream 1 StreamClosed"
      # Closed by the peer's RST_STREAM: DATA and HEADERS are STREAM_CLOSED.
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
      C.answer(peer, H2::DataFrame.new(1_u32, "x".to_slice)).should eq "stream 1 StreamClosed"
      C.answer(peer, peer.headers(1)).should eq "stream 1 StreamClosed"
      peer.connection.stream_state(1).should eq H2::StreamState::Closed
      # Closed by our RST_STREAM: frames in flight are ignored, but their
      # bytes still count toward the connection window and come back.
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.connection.reset_stream(1)
      peer.frames.should eq [H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel)] of H2::Frame
      window = peer.connection.connection_receive_window
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(100))).should be_empty
      peer.frames.should be_empty
      peer.connection.connection_receive_window.should eq window - 100
      peer.send(peer.headers(1, [C.header("x-late", "1")])).should be_empty
      peer.connection.stream_state(1).should eq H2::StreamState::Closed
      # A WINDOW_UPDATE or RST_STREAM on a closed stream is ignored.
      C.answer(peer, H2::WindowUpdateFrame.new(1_u32, 5_u32), H2::RstStreamFrame.new(1_u32, H2::ErrorCode::Cancel))
        .should eq "ok"
    end

    it_satisfies "H2-9113-5.1.1-ids", "takes odd, increasing client stream ids only" do
      C.answer(Peer.new, Peer.new.headers(2)).should eq "connection ProtocolError"
      peer = Peer.new
      peer.request(5)
      C.answer(peer, peer.headers(3)).should eq "connection ProtocolError"
      # Opening 7 closes 5's skipped neighbours implicitly: idle ids below
      # the highest are closed.
      peer = Peer.new
      peer.request(7)
      peer.connection.stream_state(1).should eq H2::StreamState::Closed
      peer.connection.highest_peer_stream_id.should eq 7
    end

    it_satisfies "H2-9113-5.1.2-concurrency", "refuses a stream over SETTINGS_MAX_CONCURRENT_STREAMS with REFUSED_STREAM" do
      peer = Peer.new(limits: limits(max_concurrent_streams: 2))
      peer.request(1, end_stream: false)
      peer.request(3, end_stream: false)
      peer.frames
      events = peer.request(5)
      reset = C.of_type(events, H2::StreamReset).first
      reset.stream_id.should eq 5
      reset.error_code.should eq H2::ErrorCode::RefusedStream
      C.resets(peer.frames).should eq [{5, H2::ErrorCode::RefusedStream}]
      # Once a stream closes there is room again.
      peer.connection.reset_stream(1)
      C.names(peer.request(7)).should eq ["RequestReceived", "StreamEnded"]
    end

    describe "stream ids up to 2^31-1 (RFC 9113 5.1.1)" do
      context "at the boundary: stream 1 and stream 2^31-1" do
        it_satisfies "H2-9113-5.1.1-ids", "opens client streams 1 and 2^31-1, and serves a peer's stream 2^31-1" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          connection = client.connection
          connection.next_stream_id.should eq 1
          connection.send_headers(1, C.request, end_stream: true)
          connection.next_stream_id.should eq 3
          connection.send_headers(2_147_483_647, C.request, end_stream: true)
          connection.stream_state(2_147_483_647).should eq H2::StreamState::HalfClosedLocal
          client.frames.compact_map(&.as?(H2::HeadersFrame)).map(&.stream_id).should eq [1_u32, 2_147_483_647_u32]

          peer = Peer.new
          C.names(peer.request(2_147_483_647)).should eq ["RequestReceived", "StreamEnded"]
          peer.connection.highest_peer_stream_id.should eq 2_147_483_647
        end
      end

      context "just past the boundary: ids 0 and -1, and the id after 2^31-1" do
        it_satisfies "H2-9113-5.1.1-ids", "refuses client ids 0 and -1, and reports that no id is left after 2^31-1" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          connection = client.connection
          {0, -1}.each do |stream_id|
            expect_raises(H2::StreamClosedError, "Stream #{stream_id} is not open, and this side cannot open it") do
              connection.send_headers(stream_id, C.request)
            end
          end
          connection.send_headers(2_147_483_645, C.request, end_stream: true)
          connection.next_stream_id.should eq 2_147_483_647
          connection.send_headers(2_147_483_647, C.request, end_stream: true)
          expect_raises(H2::ConnectionStateError, "No stream id is left after stream 2147483647; open a new connection") do
            connection.next_stream_id
          end
          # Stream ids are never reused.
          expect_raises(H2::StreamClosedError, "Stream 1 is not open, and this side cannot open it") do
            connection.send_headers(1, C.request)
          end
        end
      end
    end

    describe "ConnectionLimits#max_concurrent_streams (RFC 9113 5.1.2)" do
      context "at the boundary: limit 0, and 100 open streams at PUBLIC_SERVER's 100" do
        it_satisfies "H2-9113-5.1.2-concurrency", "advertises 0 and refuses the first stream, and serves 100 open streams at 100" do
          peer = Peer.new(limits: limits(max_concurrent_streams: 0), handshake: false)
          peer.send_bytes(H2::PREFACE)
          settings = peer.frames.first.as(H2::SettingsFrame)
          settings.list_of_settings.should contain(H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 0_u32))
          peer.send(H2::SettingsFrame.new, H2::SettingsFrame.new(ack: true))
          peer.frames
          events = peer.request(1)
          C.names(events).should eq ["StreamReset"]
          events.first.as(H2::StreamReset).error_code.should eq H2::ErrorCode::RefusedStream
          C.resets(peer.frames).should eq [{1, H2::ErrorCode::RefusedStream}]

          peer = Peer.new
          100.times do |index|
            C.names(peer.request(1 + 2 * index, end_stream: false)).should eq ["RequestReceived"]
          end
          C.resets(peer.frames).should be_empty
        end
      end

      context "just past the boundary: the 101st open stream, and a limit of -1" do
        it_satisfies "H2-9113-5.1.2-concurrency", "refuses the 101st open stream at 100 with REFUSED_STREAM, and refuses a limit of -1" do
          peer = Peer.new
          100.times { |index| peer.request(1 + 2 * index, end_stream: false) }
          peer.frames
          events = peer.request(201)
          C.names(events).should eq ["StreamReset"]
          events.first.as(H2::StreamReset).error_code.should eq H2::ErrorCode::RefusedStream
          C.resets(peer.frames).should eq [{201, H2::ErrorCode::RefusedStream}]
          peer.connection.closed?.should be_false

          limits(max_concurrent_streams: 0).max_concurrent_streams.should eq 0
          limits(max_concurrent_streams: Int32::MAX).max_concurrent_streams.should eq Int32::MAX
          expect_raises(ArgumentError, "max_concurrent_streams must not be negative") { limits(max_concurrent_streams: -1) }
        end
      end
    end
  end

  describe "errors (RFC 9113 section 5.4)" do
    it_satisfies "H2-9113-5.4-errors", "turns a connection error into GOAWAY and ConnectionTerminated, then returns no events" do
      peer = Peer.new
      peer.request(1)
      events = peer.send(H2::PingFrame.new(1_u64), H2::DataFrame.new(0_u32, Bytes.empty).as(H2::Frame))
      # The PING is answered; DATA on stream 0 is a parser connection error.
      C.names(events).should eq ["PingReceived", "ConnectionTerminated"]
      terminated = events.last.as(H2::ConnectionTerminated)
      terminated.error_code.should eq H2::ErrorCode::ProtocolError
      terminated.last_stream_id.should eq 1
      terminated.remote?.should be_false
      list_of_frames = peer.frames
      goaway = C.goaway(list_of_frames).as(H2::GoawayFrame)
      goaway.last_stream_id.should eq 1
      goaway.error_code.should eq H2::ErrorCode::ProtocolError
      peer.connection.closed?.should be_true
      peer.send(H2::PingFrame.new(2_u64)).should be_empty
      peer.frames.should be_empty
      expect_raises(H2::ConnectionClosedError) { peer.connection.send_headers(1, C.response) }
      expect_raises(H2::ConnectionClosedError) { peer.connection.ping(Bytes.new(8)) }
    end

    it_satisfies "H2-9113-4.3-compression", "answers a header block the decoder cannot read with COMPRESSION_ERROR" do
      peer = Peer.new
      C.answer(peer, H2::HeadersFrame.new(1_u32, Bytes[0x80], end_stream: true)).should eq "connection CompressionError"
      peer = Peer.new
      C.answer(peer, H2::HeadersFrame.new(1_u32, Bytes[0xbf, 0xff, 0x01], end_stream: true))
        .should eq "connection CompressionError"
    end
  end

  describe "SETTINGS (RFC 9113 section 6.5)" do
    it_satisfies "H2-CORE-6.5-settings", "acknowledges the peer's SETTINGS and reports ours once acknowledged" do
      peer = Peer.new(handshake: false)
      peer.connection.data_to_send
      peer.send_bytes(H2::PREFACE)
      settings = [H2::Setting.new(H2::SettingId::MaxFrameSize, 20_000_u32),
                  H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 7_u32)]
      events = peer.send(H2::SettingsFrame.new(settings))
      events.should eq [H2::SettingsChanged.new(settings)] of H2::Event
      peer.frames.should eq [H2::SettingsFrame.new(ack: true)] of H2::Frame
      peer.connection.peer_max_frame_size.should eq 20_000
      peer.connection.peer_max_concurrent_streams.should eq 7
      events = peer.send(H2::SettingsFrame.new(ack: true))
      acknowledged = events.first.as(H2::SettingsAcknowledged)
      acknowledged.list_of_settings.map(&.id).should eq [H2::SettingId::MaxConcurrentStreams, H2::SettingId::MaxHeaderListSize]
      # An acknowledgment with nothing outstanding is ignored.
      peer.send(H2::SettingsFrame.new(ack: true)).should be_empty
      peer.frames.should be_empty
    end

    it_satisfies "H2-CORE-6.5-settings", "applies a smaller table size and window we advertise only once acknowledged" do
      hpack = Mica::HPACK::DecodeLimits.custom(max_table_bytes: 0)
      peer = Peer.new(limits: limits(hpack_limits: hpack, initial_window_size: 100), handshake: false)
      peer.send_bytes(H2::PREFACE)
      peer.send(H2::SettingsFrame.new)
      # Before the acknowledgment the peer may use the defaults.
      C.names(peer.request(1, end_stream: false)).should eq ["RequestReceived"]
      peer.connection.stream_receive_window(1).should eq 65_535
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(1_000)))
      peer.connection.stream_receive_window(1).should eq 64_535
      peer.send(H2::SettingsFrame.new(ack: true))
      # The cut applies to the open stream too, which may go negative.
      peer.connection.stream_receive_window(1).should eq 64_535 - 65_435
      C.answer(peer, H2::DataFrame.new(1_u32, Bytes.new(1))).should eq "stream 1 FlowControlError"
      # The next block must start with a table size update to 0.
      C.answer(peer, H2::HeadersFrame.new(3_u32, Bytes[0x82, 0x87, 0x84, 0x41, 0x01, 0x61], end_stream: true))
        .should eq "connection CompressionError"
    end

    it_satisfies "H2-9113-6.5.2-push", "refuses push: PUSH_PROMISE and a server's SETTINGS_ENABLE_PUSH 1 are PROTOCOL_ERROR" do
      peer = Peer.new
      peer.request(1)
      C.answer(peer, H2::PushPromiseFrame.new(1_u32, 2_u32, peer.block(C.request))).should eq "connection ProtocolError"
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT, handshake: false)
      client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnablePush, 1_u32)]))
      C.goaway_code(client.frames).should eq H2::ErrorCode::ProtocolError
      # A client may send SETTINGS_ENABLE_PUSH 1 to a server; it is ignored.
      peer = Peer.new
      C.answer(peer, H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::EnablePush, 1_u32)])).should eq "ok"
    end

    it_satisfies "H2-CORE-6.5-settings", "resizes the encoder's table to the peer's SETTINGS_HEADER_TABLE_SIZE" do
      peer = Peer.new
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, 0_u32)]))
      peer.request(1)
      peer.connection.send_headers(1, [C.header(":status", "200"), C.header("x-a", "b")], end_stream: true)
      list_of_frames = peer.frames.reject(H2::SettingsFrame)
      block = list_of_frames.first.as(H2::HeadersFrame).field_block
      block[0].should eq 0x20 # a size update to 0 starts the block
      peer.header_blocks(list_of_frames).should eq [[C.header(":status", "200"), C.header("x-a", "b")]]
    end

    describe "the peer's SETTINGS_HEADER_TABLE_SIZE, capped at MAX_ENCODER_TABLE_SIZE (RFC 9113 6.5.2)" do
      response = [C.header(":status", "200"), C.header("x-a", "b")]

      context "at the boundary: 0 and 4,096" do
        it_satisfies "H2-CORE-6.5-settings", "sends a size update to 0, and none for 4,096" do
          H2::Connection::MAX_ENCODER_TABLE_SIZE.should eq 4_096
          peer = Peer.new
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, 0_u32)]))
          peer.request(1)
          peer.connection.send_headers(1, response, end_stream: true)
          list_of_frames = peer.frames.reject(H2::SettingsFrame)
          list_of_frames.first.as(H2::HeadersFrame).field_block[0].should eq 0x20
          peer.header_blocks(list_of_frames).should eq [response]

          peer = Peer.new
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, 4_096_u32)]))
          peer.request(1)
          peer.connection.send_headers(1, response, end_stream: true)
          list_of_frames = peer.frames.reject(H2::SettingsFrame)
          (list_of_frames.first.as(H2::HeadersFrame).field_block[0] & 0xe0).should_not eq 0x20
          peer.header_blocks(list_of_frames).should eq [response]
        end
      end

      context "just past the boundary: 4,097 and 2^32-1" do
        it_satisfies "H2-CORE-6.5-settings", "keeps the encoder's table at 4,096 for a peer value of 4,097 or 2^32-1" do
          {4_097_u32, UInt32::MAX}.each do |value|
            peer = Peer.new
            peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, value)]))
            peer.request(1)
            peer.connection.send_headers(1, response, end_stream: true)
            list_of_frames = peer.frames.reject(H2::SettingsFrame)
            (list_of_frames.first.as(H2::HeadersFrame).field_block[0] & 0xe0).should_not eq 0x20
            peer.header_blocks(list_of_frames).should eq [response]
          end
          # From 0 back up past the cap: the size updates go to 0, then to
          # 4,096 (0x3f 0xe1 0x1f), never to 4,097.
          peer = Peer.new
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, 0_u32)]))
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::HeaderTableSize, 4_097_u32)]))
          peer.request(1)
          peer.connection.send_headers(1, response, end_stream: true)
          list_of_frames = peer.frames.reject(H2::SettingsFrame)
          list_of_frames.first.as(H2::HeadersFrame).field_block[0, 4].should eq Bytes[0x20, 0x3f, 0xe1, 0x1f]
          peer.header_blocks(list_of_frames).should eq [response]
        end
      end
    end
  end

  describe "PING (RFC 9113 section 6.7)" do
    it_satisfies "H2-CORE-6.7-ping", "answers a PING with the same data and reports acknowledgments without answering" do
      peer = Peer.new
      events = peer.send(H2::PingFrame.new(0x0102030405060708_u64))
      events.first.as(H2::PingReceived).opaque.should eq Bytes[1, 2, 3, 4, 5, 6, 7, 8]
      peer.frames.should eq [H2::PingFrame.new(0x0102030405060708_u64, ack: true)] of H2::Frame
      events = peer.send(H2::PingFrame.new(9_u64, ack: true))
      events.first.as(H2::PingAcknowledged).opaque.should eq Bytes[0, 0, 0, 0, 0, 0, 0, 9]
      peer.frames.should be_empty
      peer.connection.ping("abcdefgh".to_slice)
      peer.frames.should eq [H2::PingFrame.new(IO::ByteFormat::BigEndian.decode(UInt64, "abcdefgh".to_slice))] of H2::Frame
      expect_raises(ArgumentError, /8 bytes/) { peer.connection.ping(Bytes.new(7)) }
    end
  end

  describe "GOAWAY (RFC 9113 section 6.8)" do
    it_satisfies "H2-CORE-6.8-goaway", "drains in two phases: 2^31-1 first, then the last stream id, and streams finish" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      connection = peer.connection
      connection.close
      peer.frames.should eq [H2::GoawayFrame.new(H2::MAX_STREAM_ID, H2::ErrorCode::NoError)] of H2::Frame
      # Streams opened before the second GOAWAY are still served.
      C.names(peer.request(3)).should eq ["RequestReceived", "StreamEnded"]
      connection.close
      peer.frames.should eq [H2::GoawayFrame.new(3_u32, H2::ErrorCode::NoError)] of H2::Frame
      connection.close
      peer.frames.should be_empty
      # After it new streams are ignored, but their blocks are still decoded.
      peer.request(5).should be_empty
      peer.frames.should be_empty
      peer.request(7, [C.header(":method", "GET"), C.header(":scheme", "https"), C.header(":path", "/"),
                       C.header(":authority", "example.com"), C.header("x-new", "value")]).should be_empty
      connection.closed?.should be_false
      C.names(peer.send(H2::DataFrame.new(1_u32, "x".to_slice, end_stream: true))).should eq ["DataReceived", "StreamEnded"]
      connection.send_headers(1, C.response, end_stream: true)
      connection.closed?.should be_false
      connection.send_headers(3, C.response, end_stream: true)
      connection.closed?.should be_true
    end

    it_satisfies "H2-CORE-6.8-goaway", "ends at once on close with an error code, and reports the peer's GOAWAY" do
      peer = Peer.new
      peer.request(1)
      peer.connection.close(H2::ErrorCode::InternalError)
      peer.frames.should eq [H2::GoawayFrame.new(1_u32, H2::ErrorCode::InternalError)] of H2::Frame
      peer.connection.closed?.should be_true
      peer.send(H2::PingFrame.new(1_u64)).should be_empty

      peer = Peer.new
      peer.request(1)
      events = peer.send(H2::GoawayFrame.new(0_u32, 0xabcd_u32, "bye".to_slice))
      terminated = events.first.as(H2::ConnectionTerminated)
      terminated.remote?.should be_true
      terminated.error_code.should eq H2::ErrorCode::InternalError
      terminated.error_code_value.should eq 0xabcd
      terminated.additional_data.should eq "bye".to_slice
      # An unknown code triggers nothing special: frames are still answered.
      C.names(peer.send(H2::PingFrame.new(1_u64))).should eq ["PingReceived"]
      peer.connection.closed?.should be_false
      # The peer closes after its GOAWAY; we answer until it does.
      peer.connection.send_headers(1, C.response, end_stream: true)
      peer.connection.closed?.should be_false
    end

    it_satisfies "H2-CORE-6.8-goaway", "on a client, resets the streams above the server's last stream id as REFUSED_STREAM" do
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
      connection = client.connection
      connection.send_headers(1, C.request, end_stream: true)
      connection.send_headers(3, C.request, end_stream: true)
      events = client.send(H2::GoawayFrame.new(1_u32, H2::ErrorCode::NoError))
      C.names(events).should eq ["ConnectionTerminated", "StreamReset"]
      events[1].as(H2::StreamReset).stream_id.should eq 3
      events[1].as(H2::StreamReset).error_code.should eq H2::ErrorCode::RefusedStream
      expect_raises(H2::ConnectionClosedError) { connection.send_headers(5, C.request) }
    end

    describe "the debug data of our GOAWAY, cut at MAX_DEBUG_DATA_BYTES (RFC 9113 6.8)" do
      context "at the boundary: details of 1, 255 and 256 bytes" do
        it_satisfies "H2-9113-5.4-errors", "sends a detail of up to 256 bytes whole in GOAWAY and ConnectionTerminated" do
          H2::Connection::MAX_DEBUG_DATA_BYTES.should eq 256
          {1, 255, 256}.each do |size|
            detail = "d" * size
            peer = Peer.new
            events = peer.connection.end_with_error_for_spec(H2::ErrorCode::ProtocolError, detail)
            String.new(events.last.as(H2::ConnectionTerminated).additional_data).should eq detail
            String.new(C.goaway(peer.frames).should_not(be_nil).debug_data).should eq detail
          end
        end
      end

      context "just past the boundary: a detail of 257 bytes" do
        it_satisfies "H2-9113-5.4-errors", "cuts a 257-byte detail to its first 256 bytes in GOAWAY and ConnectionTerminated" do
          peer = Peer.new
          events = peer.connection.end_with_error_for_spec(H2::ErrorCode::ProtocolError, "a" * 256 + "z")
          event = events.last.as(H2::ConnectionTerminated)
          event.error_code.should eq H2::ErrorCode::ProtocolError
          String.new(event.additional_data).should eq "a" * 256
          String.new(C.goaway(peer.frames).should_not(be_nil).debug_data).should eq "a" * 256
        end
      end
    end
  end

  describe "flow control (RFC 9113 section 6.9)" do
    it_satisfies "H2-9113-6.9-flow-data", "charges DATA, padding included, to both windows and returns credit as it is acknowledged" do
      peer = Peer.new
      connection = peer.connection
      peer.request(1, end_stream: false)
      peer.frames
      events = peer.send(H2::DataFrame.new(1_u32, Bytes.new(1_000), padding: 99_u8))
      data = events.first.as(H2::DataReceived)
      data.flow_controlled_length.should eq 1_100
      data.data.size.should eq 1_000
      connection.stream_receive_window(1).should eq 65_535 - 1_100
      connection.connection_receive_window.should eq 1_048_576 - 1_100
      # Padding is credited by the core: nothing sent until half a window
      # is consumed.
      peer.frames.should be_empty
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_384)))
      connection.acknowledge_received_data(1, data.flow_controlled_length) # over-acknowledging is capped
      connection.acknowledge_received_data(1, 32_768)
      list_of_frames = peer.frames
      list_of_frames.should eq [H2::WindowUpdateFrame.new(1_u32, 33_868_u32)] of H2::Frame
      connection.stream_receive_window(1).should eq 65_535
      # Acknowledging more than arrived credits nothing more.
      connection.acknowledge_received_data(1, 1_000_000)
      peer.frames.should be_empty
      expect_raises(ArgumentError) { connection.acknowledge_received_data(1, -1) }
    end

    it_satisfies "H2-9113-6.9-flow-data", "answers DATA over the stream window with FLOW_CONTROL_ERROR and over the connection window with GOAWAY" do
      peer = Peer.new(limits: limits(connection_window_size: 131_070))
      peer.request(1, end_stream: false)
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_384)),
        H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_383)))
      peer.connection.stream_receive_window(1).should eq 0
      peer.frames
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(1)))
      peer.frames.should eq [H2::RstStreamFrame.new(1_u32, H2::ErrorCode::FlowControlError),
                             H2::WindowUpdateFrame.new(0_u32, 65_536_u32)] of H2::Frame
      # The reset stream's bytes go back to the connection window.
      peer.connection.connection_receive_window.should eq 131_070

      peer = Peer.new(limits: limits(connection_window_size: 65_535, initial_window_size: 65_535))
      peer.request(1, end_stream: false)
      peer.request(3, end_stream: false)
      peer.send(H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_384)),
        H2::DataFrame.new(1_u32, Bytes.new(16_384)), H2::DataFrame.new(1_u32, Bytes.new(16_383)))
      C.answer(peer, H2::DataFrame.new(3_u32, Bytes.new(1))).should eq "connection FlowControlError"
    end

    it_satisfies "H2-9113-6.9-send", "never sends more DATA than the windows allow and splits it to the peer's frame size" do
      peer = Peer.new
      connection = peer.connection
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 1_u32)]))
      peer.request(1)
      connection.send_headers(1, C.response)
      peer.frames
      connection.local_flow_control_window(1).should eq 1
      connection.send_data(1, "hello".to_slice, end_stream: true).should eq 1
      list_of_frames = peer.frames
      list_of_frames.should eq [H2::DataFrame.new(1_u32, "h".to_slice)] of H2::Frame
      connection.send_data(1, "ello".to_slice, end_stream: true).should eq 0
      events = peer.send(H2::WindowUpdateFrame.new(1_u32, 100_000_u32))
      events.should eq [H2::WindowUpdated.new(1, 100_000)] of H2::Event
      # Now the connection window (65,535 - 1) is the smaller.
      connection.local_flow_control_window(1).should eq 65_534
      big = Bytes.new(40_000, 7_u8)
      connection.send_data(1, big, end_stream: true).should eq 40_000
      list_of_frames = peer.frames
      list_of_frames.map(&.payload_size).should eq [16_384, 16_384, 7_232]
      list_of_frames.last.as(H2::DataFrame).end_stream?.should be_true
      connection.stream_state(1).should eq H2::StreamState::Closed
      connection.connection_send_window.should eq 65_535 - 40_001
      expect_raises(H2::StreamClosedError) { connection.send_data(1, big) }
    end

    it_satisfies "H2-9113-6.9.1-overflow", "answers a window pushed over 2^31-1 with FLOW_CONTROL_ERROR" do
      peer = Peer.new
      C.answer(peer, H2::WindowUpdateFrame.new(0_u32, H2::MAX_WINDOW_SIZE)).should eq "connection FlowControlError"
      peer = Peer.new
      peer.request(1)
      C.answer(peer, H2::WindowUpdateFrame.new(1_u32, H2::MAX_WINDOW_SIZE)).should eq "stream 1 FlowControlError"
      peer.connection.stream_state(1).should eq H2::StreamState::Closed
    end

    it_satisfies "H2-9113-6.9.2-initial", "adjusts every open stream by an INITIAL_WINDOW_SIZE change, below zero but never over 2^31-1" do
      peer = Peer.new
      connection = peer.connection
      peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 3_u32)]))
      peer.request(1)
      peer.request(3, end_stream: false)
      connection.send_headers(1, C.response)
      connection.send_data(1, "hello".to_slice).should eq 3
      connection.stream_send_window(1).should eq 0
      events = peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 2_u32)]))
      connection.stream_send_window(1).should eq -1
      connection.stream_send_window(3).should eq 2
      C.names(events).should eq ["SettingsChanged"]
      connection.local_flow_control_window(1).should eq 0
      peer.send(H2::WindowUpdateFrame.new(1_u32, 2_u32))
      connection.local_flow_control_window(1).should eq 1
      connection.send_data(1, "llo".to_slice).should eq 1
      # A raise reports a WindowUpdated for each stream we can send on.
      events = peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 10_u32),
                                                H2::Setting.new(H2::SettingId::InitialWindowSize, 12_u32)]))
      C.of_type(events, H2::WindowUpdated).map { |event| {event.stream_id, event.delta} }.should eq [{1, 10}, {3, 10}]
      connection.stream_send_window(1).should eq 10
      # Past 2^31-1 is a connection error.
      peer.send(H2::WindowUpdateFrame.new(3_u32, (H2::MAX_WINDOW_SIZE - 20).to_u32))
      C.answer(peer, H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 100_u32)]))
        .should eq "connection FlowControlError"
    end

    describe "WINDOW_UPDATE increment and the 2^31-1 window ceiling (RFC 9113 6.9, 6.9.1)" do
      context "at the boundary: increment 1, and a window raised to exactly 2^31-1" do
        it_satisfies "H2-9113-6.9.1-overflow", "accepts increment 1 and a window that reaches exactly 2^31-1" do
          peer = Peer.new
          connection = peer.connection
          peer.request(1)
          peer.send(H2::WindowUpdateFrame.new(0_u32, 1_u32)).should eq [H2::WindowUpdated.new(0, 1)] of H2::Event
          connection.connection_send_window.should eq 65_536
          connection.send_headers(1, C.response, end_stream: false)
          peer.send(H2::WindowUpdateFrame.new(1_u32, 1_u32)).should eq [H2::WindowUpdated.new(1, 1)] of H2::Event
          connection.stream_send_window(1).should eq 65_536

          increment = (H2::MAX_WINDOW_SIZE - 65_536).to_u32
          peer.send(H2::WindowUpdateFrame.new(0_u32, increment), H2::WindowUpdateFrame.new(1_u32, increment))
            .should eq [H2::WindowUpdated.new(0, increment.to_i32), H2::WindowUpdated.new(1, increment.to_i32)] of H2::Event
          connection.connection_send_window.should eq 2_147_483_647
          connection.stream_send_window(1).should eq 2_147_483_647
          list_of_frames = peer.frames
          C.resets(list_of_frames).should be_empty
          C.goaway(list_of_frames).should be_nil
        end
      end

      context "just past the boundary: increment 0, and one byte past 2^31-1" do
        it_satisfies "H2-9113-6.9.1-overflow", "answers increment 0 with PROTOCOL_ERROR and one byte over 2^31-1 with FLOW_CONTROL_ERROR" do
          peer = Peer.new
          peer.request(1)
          C.answer_bytes(peer, S.raw(8, 0, 1_u32, S.u32(0))).should eq "stream 1 ProtocolError"
          peer = Peer.new
          C.answer_bytes(peer, S.raw(8, 0, 0_u32, S.u32(0))).should eq "connection ProtocolError"
          C.of_type(peer.list_of_events, H2::ConnectionTerminated).last.error_code.should eq H2::ErrorCode::ProtocolError

          # The connection window at 2^31-1, then one byte more.
          peer = Peer.new
          peer.send(H2::WindowUpdateFrame.new(0_u32, (H2::MAX_WINDOW_SIZE - 65_535).to_u32))
          peer.connection.connection_send_window.should eq 2_147_483_647
          C.answer(peer, H2::WindowUpdateFrame.new(0_u32, 1_u32)).should eq "connection FlowControlError"
          event = peer.list_of_events.last.as(H2::ConnectionTerminated)
          event.error_code.should eq H2::ErrorCode::FlowControlError
          String.new(event.additional_data).should eq "WINDOW_UPDATE takes the connection window over 2^31-1"

          # A stream window at 2^31-1, then one byte more.
          peer = Peer.new
          peer.request(1)
          peer.send(H2::WindowUpdateFrame.new(1_u32, (H2::MAX_WINDOW_SIZE - 65_535).to_u32))
          peer.connection.stream_send_window(1).should eq 2_147_483_647
          C.answer(peer, H2::WindowUpdateFrame.new(1_u32, 1_u32)).should eq "stream 1 FlowControlError"
          peer.connection.closed?.should be_false
        end
      end
    end

    describe "SETTINGS_INITIAL_WINDOW_SIZE and the open-stream window ceiling (RFC 9113 6.9.2)" do
      context "at the boundary: 0, and a change that takes an open stream to exactly 2^31-1" do
        it_satisfies "H2-9113-6.9.2-initial", "moves an open stream to 0 and to exactly 2^31-1" do
          peer = Peer.new
          connection = peer.connection
          peer.request(1)
          connection.send_headers(1, C.response, end_stream: false)
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 0_u32)]))
          connection.stream_send_window(1).should eq 0
          connection.send_data(1, "hello".to_slice).should eq 0

          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, H2::MAX_WINDOW_SIZE.to_u32)]))
          connection.stream_send_window(1).should eq 2_147_483_647
          connection.closed?.should be_false
          C.goaway(peer.frames).should be_nil
        end
      end

      context "just past the boundary: a change that takes an open stream to 2^31" do
        it_satisfies "H2-9113-6.9.2-initial", "answers a change that takes an open stream to 2^31 with FLOW_CONTROL_ERROR" do
          peer = Peer.new
          peer.request(1)
          peer.send(H2::WindowUpdateFrame.new(1_u32, 1_u32))
          peer.connection.stream_send_window(1).should eq 65_536
          C.answer(peer, H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, H2::MAX_WINDOW_SIZE.to_u32)]))
            .should eq "connection FlowControlError"
          event = peer.list_of_events.last.as(H2::ConnectionTerminated)
          event.error_code.should eq H2::ErrorCode::FlowControlError
          String.new(event.additional_data).should eq "SETTINGS_INITIAL_WINDOW_SIZE of 2147483647 takes stream 1's window over 2^31-1"
        end
      end
    end
  end

  describe "header blocks" do
    it_satisfies "H2-CORE-6.10-continuation", "assembles a header block from HEADERS and CONTINUATION frames" do
      peer = Peer.new
      block = peer.block(C.request + [C.header("x-long", "v" * 100)])
      events = peer.send(H2::HeadersFrame.new(1_u32, block[0, 10], end_stream: true, end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[10, 20], end_headers: false),
        H2::ContinuationFrame.new(1_u32, Bytes.empty, end_headers: false),
        H2::ContinuationFrame.new(1_u32, block[30, block.size - 30]))
      request = events.first.as(H2::RequestReceived)
      request.headers.last.should eq C.header("x-long", "v" * 100)
      # Anything else inside a block is a connection error.
      peer = Peer.new
      C.answer(peer, H2::HeadersFrame.new(1_u32, block[0, 10], end_headers: false), H2::PingFrame.new(1_u64))
        .should eq "connection ProtocolError"
      peer = Peer.new
      C.answer(peer, H2::HeadersFrame.new(1_u32, block[0, 10], end_headers: false),
        H2::ContinuationFrame.new(3_u32, block[10, block.size - 10])).should eq "connection ProtocolError"
      C.answer(Peer.new, H2::ContinuationFrame.new(1_u32, block)).should eq "connection ProtocolError"
    end

    it_satisfies "H2-9113-8.1-trailers", "takes a trailer block that ends the stream and rejects one that does not" do
      peer = Peer.new
      peer.request(1, end_stream: false)
      peer.send(H2::DataFrame.new(1_u32, "abc".to_slice))
      events = peer.send(peer.headers(1, [C.header("grpc-status", "0")], end_stream: true))
      C.names(events).should eq ["TrailersReceived", "StreamEnded"]
      events.first.as(H2::TrailersReceived).headers.should eq [C.header("grpc-status", "0")]
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer(peer, peer.headers(1, [C.header("grpc-status", "0")], end_stream: false)).should eq "stream 1 ProtocolError"
      peer = Peer.new
      peer.request(1, end_stream: false)
      C.answer(peer, peer.headers(1, [C.header(":path", "/")], end_stream: true)).should eq "stream 1 ProtocolError"
    end

    it_satisfies "H2-9113-8.1.1-content-length", "checks content-length against the DATA bytes of the request" do
      list = C.request("/upload", "POST") + [C.header("content-length", "5")]
      peer = Peer.new
      peer.request(1, list, end_stream: false)
      C.names(peer.send(H2::DataFrame.new(1_u32, "ab".to_slice), H2::DataFrame.new(1_u32, "cde".to_slice, end_stream: true)))
        .should eq ["DataReceived", "DataReceived", "StreamEnded"]
      # Too few bytes at END_STREAM, too many at any point, or none at all.
      peer = Peer.new
      peer.request(1, list, end_stream: false)
      C.answer(peer, H2::DataFrame.new(1_u32, "abcd".to_slice, end_stream: true)).should eq "stream 1 ProtocolError"
      peer = Peer.new
      peer.request(1, list, end_stream: false)
      C.answer(peer, H2::DataFrame.new(1_u32, "abc".to_slice), H2::DataFrame.new(1_u32, "def".to_slice))
        .should eq "stream 1 ProtocolError"
      C.answer(Peer.new, Peer.new.headers(1, list, end_stream: true)).should eq "stream 1 ProtocolError"
      peer = Peer.new
      peer.request(1, list, end_stream: false)
      C.answer(peer, peer.headers(1, [C.header("x-t", "1")], end_stream: true)).should eq "stream 1 ProtocolError"
      # The malformed request reaches the application only as StreamReset.
      peer = Peer.new
      events = peer.request(1, C.request + [C.header("content-length", "x")])
      C.names(events).should eq ["StreamReset"]
    end

    it_satisfies "H2-9218-priority", "reports an RFC 9218 priority field after the request" do
      peer = Peer.new
      events = peer.request(1, C.request + [C.header("priority", "u=1, i")])
      priority = C.of_type(events, H2::PriorityUpdated).first
      {priority.stream_id, priority.urgency, priority.incremental?}.should eq({1, 1, true})
      H2::FieldRules.parse_priority("i=?0, u=9, x=1").should eq({3, false})
    end
  end

  describe "#partial_frame_buffered?" do
    it_satisfies "H2-API-partial-frame", "is false once every byte was handled, even without events, and true while a frame or block is incomplete" do
      peer = Peer.new(handshake: false)
      connection = peer.connection
      connection.partial_frame_buffered?.should be_false
      # Half the preface.
      peer.send_bytes(H2::PREFACE[0, 10])
      connection.partial_frame_buffered?.should be_true
      peer.send_bytes(H2::PREFACE[10, H2::PREFACE.size - 10])
      peer.send(H2::SettingsFrame.new)
      connection.partial_frame_buffered?.should be_false
      # Complete frames that produce no event.
      peer.send(H2::PriorityFrame.new(1_u32, H2::Priority.new(0_u32, 16_u8))).should be_empty
      connection.partial_frame_buffered?.should be_false
      peer.send_bytes(HTTP2Spec.raw(0x16, 0, 0_u32, Bytes.new(8))).should be_empty
      connection.partial_frame_buffered?.should be_false
      peer.request(1)
      connection.send_headers(1, C.response, end_stream: true)
      peer.send(H2::WindowUpdateFrame.new(1_u32, 10_u32)).should be_empty
      connection.partial_frame_buffered?.should be_false
      # Half a frame: its header, then part of its payload.
      ping = C.bytes(H2::PingFrame.new(7_u64))
      peer.send_bytes(ping[0, 5]).should be_empty
      connection.partial_frame_buffered?.should be_true
      peer.send_bytes(ping[5, 7]).should be_empty
      connection.partial_frame_buffered?.should be_true
      C.names(peer.send_bytes(ping[12, ping.size - 12])).should eq ["PingReceived"]
      connection.partial_frame_buffered?.should be_false
      # A header block waiting for CONTINUATION.
      block = peer.block(C.request)
      peer.send(H2::HeadersFrame.new(3_u32, block[0, 2], end_stream: true, end_headers: false)).should be_empty
      connection.partial_frame_buffered?.should be_true
      C.names(peer.send(H2::ContinuationFrame.new(3_u32, block[2, block.size - 2]))).should eq ["RequestReceived", "StreamEnded"]
      connection.partial_frame_buffered?.should be_false
      # After a connection error nothing more is read.
      bytes = IO::Memory.new
      bytes.write(HTTP2Spec.raw(0x6, 0, 3_u32, Bytes.new(8))) # PING on stream 3: a connection error
      bytes.write(ping[0, 5])
      peer.send_bytes(bytes.to_slice)
      connection.closed?.should be_true
      connection.partial_frame_buffered?.should be_false
    end
  end

  describe "sending" do
    it_satisfies "H2-API-send", "sends informational, final and trailer blocks, splitting a long block into CONTINUATION frames" do
      peer = Peer.new
      connection = peer.connection
      peer.request(1)
      peer.frames
      connection.send_headers(1, C.response("103") + [C.header("Link", "</a.css>; rel=preload")])
      big = "x" * 40_000
      connection.send_headers(1, C.response + [C.header("x-big", big), C.header("Connection", "close"),
                                               C.header("Transfer-Encoding", "chunked")])
      connection.send_data(1, "body".to_slice)
      connection.send_trailers(1, [C.header("x-checksum", "1")])
      list_of_frames = peer.frames
      list_of_frames.map(&.type).should eq [H2::FrameType::Headers, H2::FrameType::Headers, H2::FrameType::Continuation,
                                            H2::FrameType::Continuation, H2::FrameType::Data, H2::FrameType::Headers]
      blocks = peer.header_blocks(list_of_frames)
      blocks[0].should eq C.response("103") + [C.header("link", "</a.css>; rel=preload")]
      blocks[1].should eq C.response + [C.header("x-big", big)]
      blocks[2].should eq [C.header("x-checksum", "1")]
      list_of_frames.last.as(H2::HeadersFrame).end_stream?.should be_true
      connection.stream_state(1).should eq H2::StreamState::Closed
      expect_raises(H2::StreamClosedError) { connection.send_trailers(1, [C.header("a", "b")]) }
      expect_raises(H2::StreamClosedError) { connection.send_headers(9, C.response) }
      peer.request(3, end_stream: false)
      expect_raises(H2::ConnectionStateError, /no headers/) { connection.send_data(3, "x".to_slice) }
      expect_raises(ArgumentError) { connection.send_headers(3, C.response("100"), end_stream: true) }
      connection.send_headers(3, C.response)
      expect_raises(H2::ConnectionStateError, /trailers need end_stream/) { connection.send_headers(3, C.response) }
      connection.end_stream(3)
      peer.frames.last.should eq H2::DataFrame.new(3_u32, Bytes.empty, end_stream: true)
      expect_raises(H2::StreamClosedError) { connection.reset_stream(11) }
      connection.reset_stream(1) # already closed: nothing to do
    end

    describe "outbound header blocks (RFC 9113 8.2.1, 8.3)" do
      context "at the boundary: blocks that keep every rule" do
        it_satisfies "H2-9113-8.3-outbound", "sends a valid request, informational and final response, and trailers" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.connection.send_headers(1, C.request + [C.header("x-tab", "a\tb")])
          client.connection.send_trailers(1, [C.header("grpc-status", "0")])
          client.header_blocks(client.frames).should eq [C.request + [C.header("x-tab", "a\tb")], [C.header("grpc-status", "0")]]

          peer = Peer.new
          peer.request(1)
          peer.frames
          peer.connection.send_headers(1, C.response("100"))
          peer.connection.send_headers(1, C.response("999") + [C.header("x-a", "b")])
          peer.connection.send_trailers(1, [C.header("grpc-status", "0")])
          peer.header_blocks(peer.frames).should eq [C.response("100"), C.response("999") + [C.header("x-a", "b")],
                                                     [C.header("grpc-status", "0")]]
        end

        it_satisfies "H2-9113-8.6-outbound-101", "sends :status 100 and 102, the informational codes on each side of 101" do
          peer = Peer.new
          peer.request(1)
          peer.frames
          peer.connection.send_headers(1, C.response("100"))
          peer.connection.send_headers(1, C.response("102"))
          peer.connection.send_headers(1, C.response, end_stream: true)
          peer.header_blocks(peer.frames).should eq [C.response("100"), C.response("102"), C.response]
        end
      end

      context "just past the boundary: one field that breaks a rule" do
        it_satisfies "H2-9113-8.3-outbound", "raises ArgumentError naming the rule and queues nothing" do
          peer = Peer.new
          peer.request(1)
          peer.frames
          connection = peer.connection
          {
            [C.header("x-a", "b"), C.header(":status", "200")] => "Cannot send a response on stream 1: Pseudo-header field :status after a regular field",
            C.response + [C.header("x", "a\r\nb")]             => "Cannot send a response on stream 1: Field x has a NUL, CR or LF in its value",
            C.response("099")                                  => "Cannot send a response on stream 1: :status \"099\" is not a three-digit code",
            C.response("1000")                                 => "Cannot send a response on stream 1: :status \"1000\" is not a three-digit code",
            C.response + [C.header(":path", "/")]              => "Cannot send a response on stream 1: Pseudo-header field :path is not a response field",
          }.each do |list, message|
            expect_raises(ArgumentError, message) { connection.send_headers(1, list) }
            connection.outbound_bytes.should eq 0
          end
          connection.send_headers(1, C.response)
          peer.frames
          expect_raises(ArgumentError, "Cannot send trailers on stream 1: Pseudo-header field :status in trailers") do
            connection.send_trailers(1, [C.header(":status", "200")])
          end
          expect_raises(ArgumentError, "Cannot send trailers on stream 1: Pseudo-header field :status in trailers") do
            connection.send_headers(1, [C.header(":status", "200")], end_stream: true)
          end
          connection.outbound_bytes.should eq 0
          # The stream is still open: valid trailers go out.
          connection.send_trailers(1, [C.header("grpc-status", "0")])
          peer.header_blocks(peer.frames).should eq [[C.header("grpc-status", "0")]]

          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.frames
          expect_raises(ArgumentError, "Cannot send a request on stream 1: Pseudo-header field :foo is not a request field") do
            client.connection.send_headers(1, C.request + [C.header(":foo", "bar")])
          end
          client.connection.outbound_bytes.should eq 0
          client.connection.stream_state(1).should eq H2::StreamState::Idle
          client.connection.next_stream_id.should eq 1
        end

        it_satisfies "H2-9113-8.6-outbound-101", "refuses a server's :status 101 and queues nothing" do
          peer = Peer.new
          peer.request(1)
          peer.frames
          connection = peer.connection
          expect_raises(ArgumentError,
            "Cannot send a response on stream 1: :status 101 is not allowed in HTTP/2 (RFC 9113 section 8.6)") do
            connection.send_headers(1, C.response("101"))
          end
          connection.outbound_bytes.should eq 0
          # The stream still waits for its response.
          connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote
          connection.send_headers(1, C.response, end_stream: true)
          peer.header_blocks(peer.frames).should eq [C.response]
        end
      end
    end

    it_satisfies "H2-API-client", "as a client opens streams, reads responses and checks their content-length" do
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
      connection = client.connection
      connection.next_stream_id.should eq 1
      connection.send_headers(1, C.request, end_stream: true)
      connection.next_stream_id.should eq 3
      connection.stream_state(1).should eq H2::StreamState::HalfClosedLocal
      client.header_blocks(client.frames).should eq [C.request]
      events = client.send(client.headers(1, C.response("100"), end_stream: false),
        client.headers(1, C.response + [C.header("content-length", "2")], end_stream: false),
        H2::DataFrame.new(1_u32, "ok".to_slice, end_stream: true))
      C.names(events).should eq ["InformationalResponseReceived", "ResponseReceived", "DataReceived", "StreamEnded"]
      connection.stream_state(1).should eq H2::StreamState::Closed
      # A response to HEAD carries content-length without a body.
      connection.send_headers(3, C.request("/", "HEAD"), end_stream: true)
      events = client.send(client.headers(3, C.response + [C.header("content-length", "10")], end_stream: true))
      C.names(events).should eq ["ResponseReceived", "StreamEnded"]
      # A response without :status is malformed; DATA before headers too.
      connection.send_headers(5, C.request, end_stream: true)
      C.answer(client, client.headers(5, [C.header("x", "y")])).should eq "stream 5 ProtocolError"
      connection.send_headers(7, C.request, end_stream: true)
      C.answer(client, H2::DataFrame.new(7_u32, "x".to_slice)).should eq "stream 7 ProtocolError"
      # The server may not open streams.
      C.answer(client, client.headers(2, C.response)).should eq "connection ProtocolError"
      expect_raises(H2::StreamClosedError) { Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT).connection.send_headers(2, C.request) }
    end

    it_satisfies "H2-API-client", "keeps to the server's SETTINGS_MAX_CONCURRENT_STREAMS" do
      client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
      client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 1_u32)]))
      client.connection.send_headers(1, C.request, end_stream: true)
      expect_raises(H2::ConnectionStateError, /1 concurrent/) { client.connection.send_headers(3, C.request) }
    end

    describe "#send_headers" do
      context "with a padded length" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "preserves a padded seven and refuses byte eight" do
          peer = Peer.new
          peer.request(1)
          response = C.response + [C.header("content-length", "0000000000000000007")]
          peer.connection.send_headers(1, response)
          peer.header_blocks(peer.frames).should eq [response]
          peer.connection.send_data(1, "123456".to_slice).should eq 6
          data_bytes(peer.frames).should eq 6
          error = expect_raises(ArgumentError) { peer.connection.send_data(1, "78".to_slice) }
          error.message.should eq "Cannot send DATA on stream 1: content-length 7 declared, 6 bytes sent and 2 more asked (RFC 9113 section 8.1.1)"
          peer.connection.outbound_bytes.should eq 0
          peer.connection.send_data(1, "7".to_slice, end_stream: true).should eq 1
          data_bytes(peer.frames).should eq 1
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end

      context "at the boundary: outgoing decimal fields through UInt64::MAX" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "sends the original digits and counts the full declared length" do
          {"999999999999999999", "1000000000000000000", "18446744073709551615"}.each do |value|
            peer = Peer.new
            peer.request(1)
            response = C.response + [C.header("content-length", value)]
            peer.connection.send_headers(1, response)
            peer.header_blocks(peer.frames).should eq [response]
            peer.connection.send_data(1, "abcde".to_slice).should eq 5
            data_bytes(peer.frames).should eq 5
            error = expect_raises(ArgumentError) { peer.connection.end_stream(1) }
            error.message.should eq "Cannot end stream 1: content-length #{value} declared and 5 bytes sent (RFC 9113 section 8.1.1)"
            peer.connection.outbound_bytes.should eq 0
          end
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "ends HEAD and 304 with the maximum field in HEADERS alone" do
          [{"HEAD", "200"}, {"GET", "304"}].each do |method, status|
            peer = Peer.new
            peer.request(1, C.request("/", method))
            response = C.response(status) + [C.header("content-length", "18446744073709551615")]
            peer.connection.send_headers(1, response, end_stream: true)
            list_of_frames = peer.frames
            list_of_frames.size.should eq 1
            frame = list_of_frames.first.should be_a(H2::HeadersFrame)
            frame.end_stream?.should be_true
            peer.header_blocks(list_of_frames).should eq [response]
            peer.connection.stream_state(1).should eq H2::StreamState::Closed
          end
        end
      end

      context "just past the boundary: overflow and malformed values" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "refuses overflow and non-digits before queuing a response and allows retry" do
          {"18446744073709551616", "18446744073709551620", "-1", "+5", " 5", "5,5", ""}.each do |value|
            peer = Peer.new
            peer.request(1)
            peer.frames
            peer.connection.outbound_bytes.should eq 0
            error = expect_raises(ArgumentError) do
              peer.connection.send_headers(1, C.response + [C.header("content-length", value)])
            end
            reason = value == " 5" ? "Field content-length value starts or ends with whitespace" : "Invalid content-length #{value.inspect}"
            error.message.should eq "Cannot send a response on stream 1: #{reason}"
            peer.connection.outbound_bytes.should eq 0
            peer.connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote
            peer.connection.send_headers(1, C.response)
            peer.header_blocks(peer.frames).should eq [C.response]
            peer.connection.send_data(1, "a".to_slice, end_stream: true).should eq 1
            peer.connection.stream_state(1).should eq H2::StreamState::Closed
          end
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "opens a request with the maximum after refusing one past it" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.frames
          request = C.request("/upload", "POST")
          error = expect_raises(ArgumentError) do
            client.connection.send_headers(1, request + [C.header("content-length", "18446744073709551616")])
          end
          error.message.should eq "Cannot send a request on stream 1: Invalid content-length \"18446744073709551616\""
          client.connection.outbound_bytes.should eq 0
          client.connection.stream_state(1).should eq H2::StreamState::Idle
          request += [C.header("content-length", "18446744073709551615")]
          client.connection.send_headers(1, request)
          client.header_blocks(client.frames).should eq [request]
          client.connection.stream_state(1).should eq H2::StreamState::Open
        end
      end
    end

    describe "#take_data_frame_header_for_direct_send" do
      context "with a wide declaration" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "accounts for a direct frame against a 19-digit length" do
          peer = server_declaring("1000000000000000000")
          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer.connection.take_data_frame_header_for_direct_send(1, 5, header).should be_true
          peer.connection.@streams[1].sent_content_bytes.should eq 5_u64
        end
      end

      context "at the boundary: one byte left" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "can end a padded declaration exactly" do
          peer = server_declaring("0000000000000000001")
          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer.connection.take_data_frame_header_for_direct_send(1, 1, header, end_stream: true).should be_true
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end

      context "just past the boundary: one byte too many" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "refuses a direct send past UInt64::MAX and accepts the last byte" do
          peer = server_declaring("18446744073709551615")
          stream = peer.connection.@streams[1]
          stream.sent_content_length.should eq UInt64::MAX
          # Model the final byte without sending 16 EiB.
          stream.sent_content_bytes = UInt64::MAX - 1_u64
          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer.connection.take_data_frame_header_for_direct_send(1, 2, header).should be_false
          stream.sent_content_bytes.should eq UInt64::MAX - 1_u64
          peer.connection.stream_send_window(1).should eq 65_535
          peer.connection.take_data_frame_header_for_direct_send(1, 1, header).should be_true
          stream.sent_content_bytes.should eq UInt64::MAX
          peer.connection.stream_send_window(1).should eq 65_534
          peer.connection.take_data_frame_header_for_direct_send(1, 1, header).should be_false
          stream.sent_content_bytes.should eq UInt64::MAX
          peer.connection.end_stream(1)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end
    end

    describe "#reserve_send_credit" do
      context "with a padded declaration" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "returns only the remaining credit" do
          peer = server_declaring("0000000000000000007")
          peer.connection.reserve_send_credit(1, 6).should eq 6
          peer.connection.reserve_send_credit(1, 2).should eq 1
          peer.connection.reserve_send_credit(1, 1).should eq 0
        end
      end

      context "at the boundary: UInt64::MAX" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "reserves and returns credit against UInt64::MAX" do
          peer = server_declaring("18446744073709551615")
          peer.connection.stream_send_window(1).should eq 65_535
          peer.connection.reserve_send_credit(1, 5).should eq 5
          peer.connection.stream_send_window(1).should eq 65_530
          peer.connection.return_send_credit(1, 1)
          peer.connection.stream_send_window(1).should eq 65_531
          error = expect_raises(ArgumentError) { peer.connection.end_stream(1) }
          error.message.should eq "Cannot end stream 1: content-length 18446744073709551615 declared and 4 bytes sent (RFC 9113 section 8.1.1)"
        end
      end

      context "just past the boundary: one more byte than declared" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "leaves the windows unchanged when the length is exhausted" do
          peer = server_declaring("0")
          peer.connection.reserve_send_credit(1, 1).should eq 0
          peer.connection.stream_send_window(1).should eq 65_535
          expect_raises(ArgumentError, "Negative credit -1") { peer.connection.reserve_send_credit(1, -1) }
        end
      end
    end

    describe "#send_trailers" do
      context "after sending the declared body" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "ends a padded declaration with trailers" do
          peer = server_declaring("0000000000000000001")
          peer.connection.send_data(1, "a".to_slice)
          peer.connection.send_trailers(1, [C.header("grpc-status", "0")])
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end

      context "at the boundary: zero bytes" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "accepts trailers immediately for zero" do
          peer = server_declaring("0")
          peer.connection.send_trailers(1, [C.header("grpc-status", "0")])
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end

      context "just past the boundary: one byte short" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "refuses trailers one byte before the declared maximum" do
          peer = server_declaring("18446744073709551615")
          peer.connection.@streams[1].sent_content_bytes = UInt64::MAX - 1_u64
          error = expect_raises(ArgumentError) { peer.connection.send_trailers(1, [C.header("grpc-status", "0")]) }
          error.message.should eq "Cannot end stream 1: content-length 18446744073709551615 declared and 18446744073709551614 bytes sent (RFC 9113 section 8.1.1)"
          peer.connection.outbound_bytes.should eq 0
        end
      end
    end

    describe "outbound DATA against the declared content-length (RFC 9113 8.1.1)" do
      context "at the boundary: DATA that adds up to content-length 5, and the exempt responses" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "sends 5 of 5 bytes, at once or in parts, and ends the stream" do
          peer = server_declaring("5")
          peer.connection.send_data(1, "abcde".to_slice).should eq 5
          peer.connection.end_stream(1)
          list_of_frames = peer.frames
          data_bytes(list_of_frames).should eq 5
          list_of_frames.last.should eq H2::DataFrame.new(1_u32, Bytes.empty, end_stream: true)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          peer = server_declaring("5")
          peer.connection.send_data(1, "ab".to_slice).should eq 2
          peer.connection.send_data(1, "cde".to_slice, end_stream: true).should eq 3
          data_bytes(peer.frames).should eq 5
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          # Trailers end a message whose DATA is complete.
          peer = server_declaring("5")
          peer.connection.send_data(1, "abcde".to_slice)
          peer.connection.send_trailers(1, [C.header("grpc-status", "0")])
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          # content-length 0, the smallest: the headers end the message.
          peer = Peer.new
          peer.request(1)
          peer.connection.send_headers(1, C.response + [C.header("content-length", "0")], end_stream: true)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          # A client's request body is checked the same way.
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.connection.send_headers(1, C.request("/upload", "POST") + [C.header("content-length", "5")])
          client.connection.send_data(1, "abcde".to_slice, end_stream: true).should eq 5
          client.connection.stream_state(1).should eq H2::StreamState::HalfClosedLocal
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "counts the bytes flow control let it queue, not the bytes asked" do
          peer = Peer.new
          peer.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::InitialWindowSize, 3_u32)]))
          peer.request(1)
          peer.connection.send_headers(1, C.response + [C.header("content-length", "5")])
          peer.frames
          peer.connection.send_data(1, "abcde".to_slice, end_stream: true).should eq 3
          expect_raises(ArgumentError, "Cannot end stream 1: content-length 5 declared and 3 bytes sent (RFC 9113 section 8.1.1)") do
            peer.connection.end_stream(1)
          end
          peer.send(H2::WindowUpdateFrame.new(1_u32, 2_u32))
          peer.connection.send_data(1, "de".to_slice, end_stream: true).should eq 2
          data_bytes(peer.frames).should eq 5
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "holds direct sends and send credit to the declared length" do
          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer = server_declaring("5")
          peer.connection.take_data_frame_header_for_direct_send(1, 5, header, end_stream: true).should be_true
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          peer = server_declaring("5")
          peer.connection.reserve_send_credit(1, 16_384).should eq 5
          peer.connection.return_send_credit(1, 1)
          peer.connection.reserve_send_credit(1, 16_384).should eq 1
          peer.connection.return_send_credit(1, 0)
          peer.connection.end_stream(1)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "leaves a response to HEAD and a 304 unchecked, as the peer does" do
          peer = server_declaring("5", C.request("/", "HEAD"))
          peer.connection.end_stream(1)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          peer = server_declaring("5", status: "304")
          peer.connection.end_stream(1)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed

          peer = Peer.new
          peer.request(1, C.request("/", "HEAD"))
          peer.connection.send_headers(1, C.response + [C.header("content-length", "5")], end_stream: true)
          peer.connection.stream_state(1).should eq H2::StreamState::Closed
        end
      end

      context "just past the boundary: one byte more or one byte fewer than content-length 5" do
        it_satisfies "H2-9113-8.1.1-outbound-content-length", "raises before the sixth byte is queued" do
          peer = server_declaring("5")
          expect_raises(ArgumentError,
            "Cannot send DATA on stream 1: content-length 5 declared, 0 bytes sent and 6 more asked (RFC 9113 section 8.1.1)") do
            peer.connection.send_data(1, "abcdef".to_slice)
          end
          peer.connection.outbound_bytes.should eq 0
          peer.connection.send_data(1, "abcde".to_slice)
          peer.frames
          expect_raises(ArgumentError,
            "Cannot send DATA on stream 1: content-length 5 declared, 5 bytes sent and 1 more asked (RFC 9113 section 8.1.1)") do
            peer.connection.send_data(1, "f".to_slice, end_stream: true)
          end
          peer.connection.outbound_bytes.should eq 0
          peer.connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote

          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer = server_declaring("5")
          peer.connection.take_data_frame_header_for_direct_send(1, 6, header).should be_false
          peer.connection.stream_send_window(1).should eq 65_535
        end

        it_satisfies "H2-9113-8.1.1-outbound-content-length", "raises when the stream ends one byte short, queuing nothing" do
          message = "Cannot end stream 1: content-length 5 declared and 4 bytes sent (RFC 9113 section 8.1.1)"
          peer = server_declaring("5")
          peer.connection.send_data(1, "abcd".to_slice)
          peer.frames
          expect_raises(ArgumentError, message) { peer.connection.end_stream(1) }
          expect_raises(ArgumentError, message) { peer.connection.send_trailers(1, [C.header("grpc-status", "0")]) }
          expect_raises(ArgumentError, message) { peer.connection.send_headers(1, [C.header("grpc-status", "0")], end_stream: true) }
          header = Bytes.new(H2::FRAME_HEADER_SIZE)
          peer.connection.take_data_frame_header_for_direct_send(1, 0, header, end_stream: true).should be_false
          peer.connection.outbound_bytes.should eq 0
          peer.connection.stream_state(1).should eq H2::StreamState::HalfClosedRemote

          peer = server_declaring("5")
          expect_raises(ArgumentError, "Cannot end stream 1: content-length 5 declared and 4 bytes sent (RFC 9113 section 8.1.1)") do
            peer.connection.send_data(1, "abcd".to_slice, end_stream: true)
          end
          peer.connection.outbound_bytes.should eq 0

          # Headers that end the message declare a length they cannot carry.
          peer = Peer.new
          peer.request(1)
          peer.frames
          expect_raises(ArgumentError, "Cannot end stream 1: content-length 5 declared and 0 bytes sent (RFC 9113 section 8.1.1)") do
            peer.connection.send_headers(1, C.response + [C.header("content-length", "5")], end_stream: true)
          end
          peer.connection.outbound_bytes.should eq 0

          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.frames
          expect_raises(ArgumentError, "Cannot end stream 1: content-length 5 declared and 0 bytes sent (RFC 9113 section 8.1.1)") do
            client.connection.send_headers(1, C.request("/upload", "POST") + [C.header("content-length", "5")], end_stream: true)
          end
          client.connection.outbound_bytes.should eq 0
          client.connection.stream_state(1).should eq H2::StreamState::Idle
        end
      end
    end

    describe "the server's SETTINGS_MAX_CONCURRENT_STREAMS on a client (RFC 9113 5.1.2)" do
      context "at the boundary: 0, and 3 open streams at 3" do
        it_satisfies "H2-API-client", "opens no stream at 0 and three streams at 3" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 0_u32)]))
          client.connection.peer_max_concurrent_streams.should eq 0
          expect_raises(H2::ConnectionStateError, "The peer allows 0 concurrent streams") do
            client.connection.send_headers(1, C.request)
          end

          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 3_u32)]))
          client.frames
          {1, 3, 5}.each { |stream_id| client.connection.send_headers(stream_id, C.request, end_stream: true) }
          client.frames.compact_map(&.as?(H2::HeadersFrame)).map(&.stream_id).should eq [1_u32, 3_u32, 5_u32]

          # The largest value, 2^32-1, sets no practical limit.
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::MaxConcurrentStreams, UInt32::MAX)]))
          client.connection.send_headers(1, C.request, end_stream: true)
          client.connection.stream_state(1).should eq H2::StreamState::HalfClosedLocal
        end
      end

      context "just past the boundary: a 4th stream at 3" do
        it_satisfies "H2-API-client", "refuses a 4th open stream at 3 until one closes" do
          client = Peer.new(role: H2::Role::Client, limits: H2::ConnectionLimits::CLIENT)
          client.send(H2::SettingsFrame.new([H2::Setting.new(H2::SettingId::MaxConcurrentStreams, 3_u32)]))
          {1, 3, 5}.each { |stream_id| client.connection.send_headers(stream_id, C.request, end_stream: true) }
          expect_raises(H2::ConnectionStateError, "The peer allows 3 concurrent streams") do
            client.connection.send_headers(7, C.request)
          end
          client.send(client.headers(1, C.response, end_stream: true))
          client.connection.send_headers(7, C.request, end_stream: true)
          client.connection.stream_state(7).should eq H2::StreamState::HalfClosedLocal
        end
      end
    end
  end
end

describe Mica::HTTP2::Connection do
  describe "#receive_data" do
    context "with a block" do
      it_satisfies "H2-API-reuse", "yields the events the plain call returns, in order" do
        plain = Peer.new
        with_block = Peer.new
        3.times do |index|
          request = C.bytes(plain.headers(1 + index * 2))
          expected = plain.connection.receive_data(request)
          list_of_events = [] of H2::Event
          with_block.connection.receive_data(request) { |event| list_of_events << event }
          list_of_events.should eq expected
        end
      end

      it_satisfies "H2-API-reuse", "keeps a list the plain call returns from inside nested block forms" do
        peer = Peer.new
        list_of_kept = [] of Array(H2::Event)
        list_of_sizes = [] of Int32
        3.times do |index|
          first = C.bytes(peer.headers(1 + index * 6))
          second = C.bytes(peer.headers(3 + index * 6))
          third = C.bytes(peer.headers(5 + index * 6))
          is_outer_first = true
          peer.connection.receive_data(first) do |_event|
            next unless is_outer_first
            is_outer_first = false
            is_inner_first = true
            peer.connection.receive_data(second) do |_inner_event|
              next unless is_inner_first
              is_inner_first = false
              kept = peer.connection.receive_data(third)
              list_of_sizes << kept.size
              list_of_kept << kept
            end
          end
        end
        # Each kept list still holds its events after the outer calls end.
        list_of_kept.map(&.size).should eq list_of_sizes
        list_of_sizes.should eq [2, 2, 2]
      end
    end
  end

  describe "#data_to_send" do
    context "with a block" do
      it_satisfies "H2-API-reuse", "yields the bytes the plain call returns, then gives its buffer back to OutboundBin and holds none" do
        bin = H2::OutboundBin::INSTANCE
        # The bin is shared by every connection in the process: empty it,
        # so it has room for the buffer given back below, and refill it
        # afterwards. Which buffer the bin hands out next is its own
        # business; the spec checks only what the connection holds.
        list_of_drained = Array.new(bin.count_of_idle_buffers) { bin.take }
        begin
          plain = Peer.new
          with_block = Peer.new
          plain.frames
          with_block.frames
          3.times do |index|
            stream_id = 1 + index * 2
            [plain, with_block].each do |peer|
              peer.request(stream_id)
              peer.connection.send_headers(stream_id, C.response + [C.header("x-index", index.to_s)])
              peer.connection.send_data(stream_id, "body".to_slice, end_stream: true)
            end
            expected = plain.connection.data_to_send
            with_block.connection.@outbound.should_not be_nil
            idle_before = bin.count_of_idle_buffers
            list_of_yields = [] of Bytes
            with_block.connection.data_to_send { |bytes| list_of_yields << bytes.dup }
            list_of_yields.should eq [expected]
            # At rest the connection holds no outbound buffer (the
            # header-block buffer is only ever held inside `send_headers`),
            # and the bin got the yielded one back.
            with_block.connection.outbound_bytes.should eq 0
            with_block.connection.@outbound.should be_nil
            bin.count_of_idle_buffers.should eq idle_before + 1
          end

          count = 0
          with_block.connection.data_to_send { count += 1 }
          count.should eq 0
        ensure
          list_of_drained.each { |buffer| bin.give_back(buffer) }
        end
      end

      it_satisfies "H2-API-reuse", "sends frames the block queues with the next call" do
        peer = Peer.new
        peer.frames
        peer.request(1)
        peer.connection.send_headers(1, C.response)
        list_of_frames = [] of H2::Frame
        peer.connection.data_to_send do |bytes|
          # Called back from inside the block: the DATA frame must not be lost.
          peer.connection.send_data(1, "late".to_slice, end_stream: true)
          H2::FrameParser.new(limits: C::PEER_FRAME_LIMITS, expect_preface: false).feed(bytes) { |frame| list_of_frames << frame }
        end
        list_of_frames.map(&.type).should eq [H2::FrameType::Headers]
        peer.frames.should eq [H2::DataFrame.new(1_u32, "late".to_slice, end_stream: true)]
      end

      it_satisfies "H2-API-reuse", "encodes a header block after one larger than RETAINED_BUFFER_BYTESIZE correctly" do
        peer = Peer.new
        peer.frames
        peer.request(1)
        peer.request(3)
        peer.frames
        big = "x" * (H2::Connection::RETAINED_BUFFER_BYTESIZE + 100)
        peer.connection.send_headers(1, C.response + [C.header("x-big", big)], end_stream: true)
        peer.connection.send_headers(3, C.response("204") + [C.header("x-small", "1")], end_stream: true)
        list_of_blocks = peer.header_blocks(peer.frames)
        list_of_blocks.should eq [C.response + [C.header("x-big", big)], C.response("204") + [C.header("x-small", "1")]]
      end

      it_satisfies "H2-API-reuse", "lets go of an outbound buffer grown past RETAINED_BUFFER_BYTESIZE" do
        bin = H2::OutboundBin::INSTANCE
        # Emptied so the bin has room for every buffer given back; refilled
        # afterwards.
        list_of_drained = Array.new(bin.count_of_idle_buffers) { bin.take }
        begin
          peer = Peer.new
          peer.frames
          peer.request(1)
          peer.frames
          peer.connection.send_headers(1, C.response)
          # Within the default 65,535-byte windows; the core splits it into frames.
          large = H2::Connection::RETAINED_BUFFER_BYTESIZE + 1
          peer.connection.send_data(1, Bytes.new(large), end_stream: true).should eq large
          idle_before = bin.count_of_idle_buffers
          peer.connection.data_to_send { }
          # The large buffer went to the collector, not to the bin.
          bin.count_of_idle_buffers.should eq idle_before
          peer.connection.@outbound.should be_nil
          peer.request(3)
          peer.connection.send_headers(3, C.response, end_stream: true)
          idle_before = bin.count_of_idle_buffers
          peer.connection.data_to_send { }
          # A small one goes back to the bin.
          bin.count_of_idle_buffers.should eq idle_before + 1
        ensure
          list_of_drained.each { |buffer| bin.give_back(buffer) }
        end
      end

      it_satisfies "H2-API-reuse", "keeps at most MAX_RETAINED_BYTESIZE of buffers once a burst is sent" do
        peer = Peer.new
        peer.frames
        # A burst: 150 requests in one read, a large header block, and
        # 60,000 bytes of DATA in one write.
        burst = IO::Memory.new
        150.times { |index| burst.write(C.bytes(peer.headers(1 + index * 2))) }
        peer.connection.receive_data(burst.to_slice) { }
        large_value = "x" * (H2::Connection::RETAINED_BUFFER_BYTESIZE * 2)
        peer.connection.send_headers(1, C.response + [C.header("x-large", large_value)])
        peer.connection.send_data(1, Bytes.new(60_000), end_stream: true)
        peer.connection.data_to_send { }
        # The next small exchanges, as a connection going idle sends them.
        2.times do |index|
          stream_id = 3 + index * 2
          peer.connection.send_headers(stream_id, C.response, end_stream: true)
          peer.connection.data_to_send { }
          peer.connection.receive_data(C.bytes(peer.headers(301 + index * 2))) { }
        end
        # The small exchanges after the burst keep less than one buffer's
        # worth in all, so this also fails if the 8 KiB header block's
        # buffer were kept.
        peer.connection.retained_bytesize.should be <= H2::Connection::RETAINED_BUFFER_BYTESIZE
      end

      it_satisfies "H2-API-reuse", "keeps at most MAX_RETAINED_BYTESIZE when both event lists are full, also while a full-size frame arrives" do
        peer = Peer.new
        peer.frames
        # Reads of 64 events (32 requests, each RequestReceived and
        # StreamEnded) grow a list past room for RETAINED_EVENT_COUNT, so
        # it is let go; reads of 48 events then leave both lists as full as
        # a kept list gets. Each read's streams are answered and closed,
        # except the last two, which carry the large responses below.
        next_stream_id = 1
        list_of_open_streams = [] of Int32
        {64, 64, 48, 48}.each_with_index do |event_count, read_index|
          burst = IO::Memory.new
          list_of_stream_ids = Array.new(event_count // 2) { |offset| next_stream_id + offset * 2 }
          next_stream_id += event_count
          list_of_stream_ids.each { |stream_id| burst.write(C.bytes(peer.headers(stream_id))) }
          events_seen = 0
          peer.connection.receive_data(burst.to_slice) { events_seen += 1 }
          events_seen.should eq event_count
          list_of_open_streams = list_of_stream_ids.pop(2) if read_index == 3
          list_of_stream_ids.each { |stream_id| peer.connection.send_headers(stream_id, C.response, end_stream: true) }
          peer.connection.data_to_send { }
        end
        # Two flushes of about 4 KB (header values differ, so neither is
        # sent as an index): the outbound and header-block buffers they
        # grow go back to OutboundBin, so the connection keeps neither.
        list_of_open_streams.zip({'y', 'z'}) do |stream_id, filler|
          peer.connection.send_headers(stream_id, C.response + [C.header("x-large", filler.to_s * 3_000)])
          peer.connection.send_data(stream_id, Bytes.new(1_000), end_stream: true)
          peer.connection.data_to_send { }
        end
        peer.connection.@outbound.should be_nil
        peer.connection.retained_bytesize.should be <= H2::Connection::MAX_RETAINED_BYTESIZE
        # A full-size frame still arriving, one byte short: the parser
        # holds that whole frame, and the bound still holds.
        pending = C.bytes(H2::DataFrame.new(next_stream_id.to_u32, Bytes.new(H2::DEFAULT_MAX_FRAME_SIZE)))
        peer.connection.receive_data(pending[0, pending.size - 1].dup) { }
        peer.connection.@parser.retained_bytesize.should eq H2::FRAME_HEADER_SIZE + H2::DEFAULT_MAX_FRAME_SIZE
        peer.connection.retained_bytesize.should be <= H2::Connection::MAX_RETAINED_BYTESIZE
        # The arithmetic in the constant's comment: two event lists of 64
        # 48-byte events, a given-back header list of 32 24-byte fields and
        # one 16,393-byte frame.
        {% if flag?(:bits64) %}
          H2::Connection::MAX_RETAINED_BYTESIZE.should eq 23_305
        {% end %}
      end
    end
  end
end
