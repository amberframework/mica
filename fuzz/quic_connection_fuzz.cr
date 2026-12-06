require "../spec/quic/fake_peer"

# Random 1-RTT traffic for Mica::QUIC::ServerConnection's streams and flow
# control, shared by spec/quic/connection_property_spec.cr and
# fuzz/quic_connection_campaign.cr. Each case completes a handshake with the
# fake client (random stream credit), then runs a random sequence of
# client packets (STREAM, RESET_STREAM, STOP_SENDING, MAX_DATA,
# MAX_STREAM_DATA, MAX_STREAMS, the BLOCKED frames, PING and ACK, on valid
# and invalid stream IDs, some with their plaintext bytes overwritten), the
# server application's actions (open, queue, consume, reset, stop sending),
# clock steps with deadlines, and sends, checking after every step:
#
# - no call raises (an application call on a stream it may not use raises
#   `ArgumentError`, which is the application's error and is counted);
# - every datagram is at most 1,200 bytes and the client opens and parses
#   all of it;
# - each stream's delivered bytes start where the last delivery ended, match
#   what the client sent there, and stop after the FIN;
# - every STREAM frame the server sends carries the bytes the application
#   queued at that offset, within the client's stream and connection credit;
# - a connection the server closes names a transport error code of RFC 9000
#   section 20.1, and sends nothing after its CONNECTION_CLOSE.
module QUICConnectionFuzz
  LIMITS = QUIC::ConnectionLimits.custom(initial_max_data: 20_000_u64, initial_max_stream_data: 4_000_u64,
    initial_max_streams_bidi: 6_u64, initial_max_streams_uni: 3_u64, max_stream_reassembly_gaps: 8, max_ack_ranges: 64)

  # The byte the client sends at *offset* of *stream_id*.
  def self.client_byte(stream_id : UInt64, offset : UInt64) : UInt8
    ((stream_id &* 31 &+ offset &* 7) % 251).to_u8
  end

  # The byte the server application queues at *offset* of *stream_id*.
  def self.server_byte(stream_id : UInt64, offset : UInt64) : UInt8
    ((stream_id &* 17 &+ offset &* 13) % 241).to_u8
  end

  # What one case did, for the campaign's totals.
  record Outcome, failure : String?, closing_error_code : UInt64?, application_errors : Int32, delivered_bytes : Int64

  # One random case. `run` returns its outcome.
  class FuzzCase
    @client : QUICSpec::FakeClient
    @connection : QUIC::ServerConnection
    @now = 200.milliseconds
    # Per stream: the next offset the application expects, and the FIN.
    @next_delivered_offset_by_stream = Hash(UInt64, UInt64).new(0_u64)
    @list_of_finished_streams = Set(UInt64).new
    # Per stream the server sends on: bytes the application queued, and
    # whether it ended the stream.
    @queued_end_by_stream = Hash(UInt64, UInt64).new(0_u64)
    @list_of_streams_the_application_ended = Set(UInt64).new
    @list_of_server_streams = [] of UInt64
    # The credit the client gave: per stream, and for the connection.
    @client_max_stream_data_by_stream = {} of UInt64 => UInt64
    @client_max_data : UInt64
    @highest_offset_received_by_stream = Hash(UInt64, UInt64).new(0_u64)
    # Bytes the client sent per stream (the next new offset).
    @client_sent_end_by_stream = Hash(UInt64, UInt64).new(0_u64)
    @closing_error_code : UInt64? = nil
    @has_the_close_been_sent = false
    @application_errors = 0
    # Once a packet's plaintext was overwritten the client no longer knows
    # what it sent, so the content and credit checks stop; the rest go on.
    @were_bytes_overwritten = false
    @delivered_bytes = 0_i64

    def initialize(@random : Random)
      client = QUICSpec::FakeClient.new
      client.initial_max_stream_data = random.rand(0_u64..8_000_u64)
      client.initial_max_data = random.rand(0_u64..30_000_u64)
      client.initial_max_streams_bidi = random.rand(0_u64..4_u64)
      client.initial_max_streams_uni = random.rand(0_u64..3_u64)
      @client_max_data = client.initial_max_data
      @client, @connection = QUICSpec.complete_handshake(LIMITS, client)
      @connection.take_list_of_events
    end

    def run(step_count : Int32) : Outcome
      step_count.times do
        break if @connection.closed?
        case @random.rand(10)
        when 0, 1, 2, 3, 4 then send_client_packet
        when 5, 6          then act_as_the_application
        when 7             then advance_the_clock
        else                    drain_datagrams
        end
        check_events
      end
      drain_datagrams
      check_events
      Outcome.new(nil, @closing_error_code, @application_errors, @delivered_bytes)
    rescue failure : CaseFailure
      Outcome.new(failure.message, @closing_error_code, @application_errors, @delivered_bytes)
    rescue error
      STDERR.puts error.inspect_with_backtrace if ENV["QUIC_FUZZ_TRACE"]?
      Outcome.new("raised #{error.class}: #{error.message}", @closing_error_code, @application_errors, @delivered_bytes)
    end

    class CaseFailure < Exception
    end

    private def fail(message : String) : NoReturn
      raise CaseFailure.new(message)
    end

    private def random_stream_id : UInt64
      if @random.rand(20) == 0
        @random.rand(0_u64..80_u64)
      elsif @random.rand(4) == 0 && !@list_of_server_streams.empty?
        @list_of_server_streams[@random.rand(@list_of_server_streams.size)]
      elsif @random.rand(4) == 0
        # A client unidirectional stream within the limit of 3.
        @random.rand(0_u64..2_u64) * 4 + 2_u64
      else
        # A client bidirectional stream within the limit of 6.
        @random.rand(0_u64..5_u64) * 4
      end
    end

    private def send_client_packet : Nil
      list_of_frames = Array(QUIC::Frame).new(@random.rand(1..4)) { random_frame }
      if @random.rand(3) == 0
        if ack = @client.ack_frame_for(QUIC::EncryptionLevel::Application)
          list_of_frames.unshift(ack)
        end
      end
      @now += @random.rand(0..3).milliseconds
      if @random.rand(12) == 0
        payload = IO::Memory.new
        list_of_frames.each(&.write(payload))
        plaintext = payload.to_slice.dup
        @random.rand(1..3).times { plaintext[@random.rand(plaintext.size)] = @random.rand(256).to_u8 } unless plaintext.empty?
        @were_bytes_overwritten = true
        plaintext = Bytes[0x01, 0x01, 0x01] if plaintext.size < 3
        @connection.receive_datagram(@client.packet_from_plaintext(QUIC::EncryptionLevel::Application, plaintext), @now)
      else
        @connection.receive_datagram(@client.packet(QUIC::EncryptionLevel::Application, list_of_frames), @now)
      end
    end

    private def random_frame : QUIC::Frame
      stream_id = random_stream_id
      case @random.rand(14)
      when 0, 1, 2, 3, 4, 5 then random_stream_frame(stream_id)
      when 6                then QUIC::ResetStreamFrame.new(stream_id, @random.rand(0_u64..9_u64), random_final_size(stream_id))
      when 7                then QUIC::StopSendingFrame.new(stream_id, @random.rand(0_u64..9_u64))
      when 8
        @client_max_data = {@client_max_data, @client_max_data + @random.rand(0_u64..9_000_u64)}.max
        QUIC::MaxDataFrame.new(@random.rand(4) == 0 ? @random.rand(0_u64..@client_max_data) : @client_max_data)
      when 9
        current = @client_max_stream_data_by_stream[stream_id]? || @client.initial_max_stream_data
        raised = current + @random.rand(0_u64..6_000_u64)
        @client_max_stream_data_by_stream[stream_id] = raised
        QUIC::MaxStreamDataFrame.new(stream_id, raised)
      when 10 then QUIC::MaxStreamsFrame.new(@random.rand(2) == 0, @random.rand(0_u64..12_u64))
      when 11 then QUIC::DataBlockedFrame.new(@random.rand(0_u64..30_000_u64))
      when 12 then QUIC::StreamDataBlockedFrame.new(stream_id, @random.rand(0_u64..8_000_u64))
      else         @random.rand(2) == 0 ? QUIC::PingFrame.new : QUIC::StreamsBlockedFrame.new(@random.rand(2) == 0, @random.rand(0_u64..12_u64))
      end
    end

    private def random_stream_frame(stream_id : UInt64) : QUIC::StreamFrame
      sent_end = @client_sent_end_by_stream[stream_id]
      offset = case @random.rand(6)
               when 0 then @random.rand(0_u64..(sent_end + 1))
               when 1 then @random.rand(0_u64..5_000_u64)
               else        sent_end
               end
      length = @random.rand(5) == 0 ? @random.rand(0..2_000) : @random.rand(0..400)
      stream_data = Bytes.new(length) { |index| QUICConnectionFuzz.client_byte(stream_id, offset + index) }
      @client_sent_end_by_stream[stream_id] = {sent_end, offset + length}.max
      QUIC::StreamFrame.new(stream_id, offset, stream_data, ends_the_stream: @random.rand(6) == 0)
    end

    private def random_final_size(stream_id : UInt64) : UInt64
      sent_end = @client_sent_end_by_stream[stream_id]
      @random.rand(3) == 0 ? @random.rand(0_u64..(sent_end + 50)) : sent_end
    end

    private def act_as_the_application : Nil
      case @random.rand(7)
      when 0
        stream_id = @random.rand(2) == 0 ? @connection.open_bidirectional_stream : @connection.open_unidirectional_stream
        @list_of_server_streams << stream_id if stream_id
      when 1, 2
        stream_id = @random.rand(3) == 0 || @list_of_server_streams.empty? ? random_stream_id : @list_of_server_streams.sample(@random)
        queue_on(stream_id)
      when 3
        list_of_deliveries = @next_delivered_offset_by_stream.to_a
        stream_id, delivered_end = list_of_deliveries.empty? ? {random_stream_id, 0_u64} : list_of_deliveries.sample(@random)
        call_the_application { @connection.mark_stream_data_consumed(stream_id, @random.rand(0..(delivered_end.to_i32 + 10))) }
      when 4 then call_the_application { @connection.reset_stream(random_stream_id, @random.rand(0_u64..9_u64)) }
      when 5 then call_the_application { @connection.stop_sending(random_stream_id, @random.rand(0_u64..9_u64)) }
      else
        @connection.queue_new_token(Bytes.new(@random.rand(1..40), 0x54_u8))
      end
    end

    private def queue_on(stream_id : UInt64) : Nil
      return if @list_of_streams_the_application_ended.includes?(stream_id)
      queued_end = @queued_end_by_stream[stream_id]
      length = @random.rand(0..3_000)
      stream_data = Bytes.new(length) { |index| QUICConnectionFuzz.server_byte(stream_id, queued_end + index) }
      ends_the_stream = @random.rand(4) == 0
      call_the_application do
        if @connection.queue_stream_data(stream_id, stream_data, ends_the_stream: ends_the_stream)
          @queued_end_by_stream[stream_id] = queued_end + length
          @list_of_streams_the_application_ended << stream_id if ends_the_stream
        end
      end
    end

    private def call_the_application(&) : Nil
      yield
    rescue ArgumentError
      @application_errors += 1
    end

    private def advance_the_clock : Nil
      deadline = @connection.next_deadline
      @now = if deadline && @random.rand(2) == 0
               {deadline, @now}.max
             else
               @now + @random.rand(1..400).milliseconds
             end
      @connection.handle_deadline(@now)
    end

    private def drain_datagrams : Nil
      @connection.each_datagram_to_send(@now) do |datagram|
        fail "a #{datagram.size}-byte datagram" if datagram.size > QUIC::MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        fail "a datagram after CONNECTION_CLOSE" if @has_the_close_been_sent
        @client.open_datagram(datagram.dup).each do |packet|
          packet.list_of_frames.each { |frame| check_frame_sent(frame) }
        end
      end
    end

    private def check_frame_sent(frame : QUIC::Frame) : Nil
      if frame.is_a?(QUIC::ConnectionCloseFrame)
        @has_the_close_been_sent = true
      elsif frame.is_a?(QUIC::StreamFrame) && !@were_bytes_overwritten
        stream_id = frame.stream_id
        frame.stream_data.each_with_index do |byte, index|
          next if byte == QUICConnectionFuzz.server_byte(stream_id, frame.offset + index)
          fail "stream #{stream_id} byte at #{frame.offset + index} is not the byte queued there"
        end
        end_offset = frame.offset + frame.stream_data.size
        fail "stream #{stream_id} sent past what was queued" if end_offset > @queued_end_by_stream[stream_id]
        credit = @client_max_stream_data_by_stream[stream_id]? || @client.initial_max_stream_data
        fail "stream #{stream_id} sent to #{end_offset}, past the client's credit #{credit}" if end_offset > credit
        previous_highest = @highest_offset_received_by_stream[stream_id]
        @highest_offset_received_by_stream[stream_id] = end_offset if end_offset > previous_highest
        total = @highest_offset_received_by_stream.values.sum
        fail "the connection sent #{total} bytes, past the client's MAX_DATA #{@client_max_data}" if total > @client_max_data
      end
    end

    private def check_events : Nil
      @connection.take_list_of_events.each do |event|
        if event.is_a?(QUIC::StreamDataReceived)
          stream_id = event.stream_id
          fail "stream #{stream_id} delivered after its FIN" if @list_of_finished_streams.includes?(stream_id)
          expected_offset = @next_delivered_offset_by_stream[stream_id]
          fail "stream #{stream_id} delivered at #{event.offset}, expected #{expected_offset}" if event.offset != expected_offset
          event.stream_data.each_with_index do |byte, index|
            next if @were_bytes_overwritten || byte == QUICConnectionFuzz.client_byte(stream_id, event.offset + index)
            fail "stream #{stream_id} delivered a wrong byte at #{event.offset + index}"
          end
          @next_delivered_offset_by_stream[stream_id] = expected_offset + event.stream_data.size
          @delivered_bytes += event.stream_data.size
          @list_of_finished_streams << stream_id if event.ends_the_stream?
        elsif event.is_a?(QUIC::StreamReset)
          @list_of_finished_streams << event.stream_id
        elsif event.is_a?(QUIC::ConnectionClosed)
          @closing_error_code = event.error_code
          unless event.closed_by_peer? || event.application_error?
            code = event.transport_error_code
            fail "closed with an unnamed transport error code #{event.error_code}" unless code && QUIC::TransportErrorCode.valid?(code)
          end
        end
      end
    end
  end
end
