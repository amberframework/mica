module Mica::QUIC
  # The server side of one QUIC connection, sans-IO: datagrams and a clock
  # in; datagrams, events and a next deadline out. It runs the handshake
  # to a 1-RTT connection (RFC 9000 and RFC 9001), with the TLS handshake
  # and packet protection behind `HandshakeDriver`, `PacketProtector` and
  # `InitialKeysProvider`.
  #
  # What it does:
  #
  # - splits coalesced packets, removes header protection, decodes packet
  #   numbers and opens payloads; a packet that fails to open is dropped
  #   silently (RFC 9001, section 5.2), and a packet whose reserved bits are
  #   set once opened closes the connection with PROTOCOL_VIOLATION;
  # - reassembles CRYPTO data per encryption level, within
  #   `ConnectionLimits#max_crypto_buffer_bytes`, and feeds the handshake;
  # - acknowledges what it receives in each packet number space and sends
  #   the handshake's CRYPTO data, coalescing Initial, Handshake and 1-RTT
  #   packets in datagrams of at most 1,200 bytes, and padding every datagram
  #   that carries an Initial packet to 1,200 bytes (section 14.1);
  # - sends no more than three times the bytes received until a Handshake
  #   packet from the client validates its address (section 8.1);
  # - discards the Initial keys when it first opens a Handshake packet, and
  #   the Handshake keys when the handshake completes, which confirms it on
  #   a server; then it sends HANDSHAKE_DONE (RFC 9001, sections 4.1.2 and
  #   4.9);
  # - holds 1-RTT packets that arrive before the handshake completes and
  #   opens them after (RFC 9001, section 5.7);
  # - recovers from loss as RFC 9002 describes (`LossDetection`): RTT
  #   samples from ACK frames, loss by packet and time threshold, a probe
  #   timeout with exponential backoff, and the CRYPTO ranges and
  #   HANDSHAKE_DONE of lost packets sent again as new frames in new
  #   packets (RFC 9000, section 13.3);
  # - holds ack-eliciting packets to a `CongestionController`'s window
  #   (`NewRenoCongestionController` unless another is given) and spreads
  #   them with a `Pacer`; packets that carry only ACK frames or
  #   CONNECTION_CLOSE are never held back, and probe packets may exceed
  #   the window (RFC 9002, sections 7.5 and 7.7);
  # - runs the connection's streams and flow control (`StreamMultiplexer`,
  #   RFC 9000 sections 2 to 4) once the handshake completes: client streams
  #   open as their frames arrive, the application opens server streams,
  #   queues bytes on them, says how many received bytes it consumed, and
  #   resets or stops streams; STREAM frames fill each packet to the byte,
  #   round-robin across the streams with data, within the congestion
  #   window, the pacer and the client's credit;
  # - closes silently at the idle or handshake timeout, the idle timeout
  #   never under three times the current PTO (RFC 9000, section 10.1).
  #
  # 1-RTT frames for connection IDs and paths (NEW_CONNECTION_ID,
  # RETIRE_CONNECTION_ID, PATH_CHALLENGE, PATH_RESPONSE) are parsed and
  # checked, then ignored; their packets are acknowledged.
  #
  # ```
  # connection = Mica::QUIC::ServerConnection.new(first_datagram,
  #   limits: Mica::QUIC::ConnectionLimits::PUBLIC_SERVER, now: now, local_connection_id: random_connection_id,
  #   initial_keys_provider: provider) { |local_transport_parameters| driver_for(local_transport_parameters) }
  # connection.each_datagram_to_send(now) { |datagram| socket.send(datagram, peer_address) }
  # connection.receive_datagram(bytes, now)
  # connection.next_deadline # => Time::Span?, for the caller's timer
  # connection.handle_deadline(now)
  # connection.take_list_of_events # => [StreamOpened, StreamDataReceived, ...]
  # stream_id = connection.open_bidirectional_stream
  # connection.queue_stream_data(stream_id, response_bytes, ends_the_stream: true) if stream_id
  # ```
  class ServerConnection
    # Ack-eliciting datagrams a PTO lets out past the congestion window,
    # the pacer and the sent-packet record bound (RFC 9002, section 6.2.4:
    # one or two).
    PROBE_DATAGRAMS_PER_TIMEOUT = 2

    # The ack_delay_exponent assumed for the peer until its transport
    # parameters are read (RFC 9000, section 18.2).
    private DEFAULT_PEER_ACK_DELAY_EXPONENT = 3

    # ACK Delay values are capped at 2^40 microseconds before they are
    # scaled, so the shift cannot overflow.
    private MAXIMUM_ACK_DELAY_MICROSECONDS = 1_u64 << 40

    # The largest datagram this end sends. The congestion controller's
    # max_datagram_size must equal it, so the window and the pacer's burst
    # count in the datagrams actually sent (RFC 9002, Appendix B.2).
    MAXIMUM_SENT_DATAGRAM_BYTESIZE = MINIMUM_INITIAL_DATAGRAM_BYTESIZE

    # The ack_delay_exponent this end uses (the protocol default, so it is
    # not sent as a transport parameter).
    ACK_DELAY_EXPONENT = 3

    # Header protection samples 16 bytes starting 4 bytes after the packet
    # number begins (RFC 9001, section 5.4.2), so the packet number, payload
    # and tag together must reach 4 + 16 bytes.
    private MINIMUM_SAMPLED_BYTESIZE = 4

    getter local_connection_id : Bytes
    # The Destination Connection ID of the client's first Initial.
    getter original_destination_connection_id : Bytes
    # The client's Source Connection ID, which this end's packets carry as
    # their Destination Connection ID.
    getter peer_connection_id : Bytes
    getter limits : ConnectionLimits
    # The client's transport parameters, once the handshake has read them.
    getter peer_transport_parameters : TransportParameters?
    getter? handshake_complete : Bool = false
    getter? address_validated : Bool = false
    # True once the connection has ended: nothing more is sent or read.
    getter? closed : Bool = false

    @handshake_driver : HandshakeDriver
    @list_of_events = [] of Event
    @list_of_spaces : Array(PacketNumberSpace)
    @bytes_received = 0_i64
    @bytes_sent = 0_i64
    @created_at : Time::Span
    @last_activity_at : Time::Span
    @handshake_done_pending = false
    @handshake_done_acknowledged = false
    @loss_detection : LossDetection
    @pacer : Pacer
    @probe_datagrams_owed = 0
    @peer_ack_delay_exponent = DEFAULT_PEER_ACK_DELAY_EXPONENT
    @pending_close_frame : ConnectionCloseFrame? = nil
    @list_of_early_one_rtt_packets = [] of Bytes
    @header_protection_mask = Bytes.new(5)
    @handshake_driver_wiped = false
    @stream_multiplexer : StreamMultiplexer
    # NEW_TOKEN tokens waiting to be sent (RFC 9000, section 19.7).
    @list_of_new_tokens_to_send = [] of Bytes

    # Starts a connection from the client's first datagram, which must hold
    # a version 1 Initial packet with a Destination Connection ID of at
    # least 8 bytes in a datagram of at least 1,200 bytes; otherwise raises
    # `MalformedPacketError` and the caller drops the datagram.
    #
    # *initial_keys_provider* derives the Initial keys. The block receives
    # this end's encoded transport parameters (with
    # original_destination_connection_id and initial_source_connection_id,
    # RFC 9000 section 7.3) and returns the `HandshakeDriver` to use; the
    # first datagram is then processed. *congestion_controller* holds
    # ack-eliciting packets to its window; it starts empty, is this
    # connection's alone, and its max_datagram_size must be
    # `MAXIMUM_SENT_DATAGRAM_BYTESIZE` (otherwise `ArgumentError`).
    def initialize(first_datagram : Bytes, *, @limits : ConnectionLimits, now : Time::Span, local_connection_id : Bytes,
                   initial_keys_provider : InitialKeysProvider,
                   congestion_controller : CongestionController = NewRenoCongestionController.new,
                   & : Bytes -> HandshakeDriver)
      if first_datagram.size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        raise MalformedPacketError.new("a client's first datagram is #{first_datagram.size} bytes, under 1200")
      end
      unless 1 <= local_connection_id.size <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("a server's connection ID is 1 to 20 bytes")
      end
      unless congestion_controller.max_datagram_size == MAXIMUM_SENT_DATAGRAM_BYTESIZE
        raise ArgumentError.new("the congestion controller counts #{congestion_controller.max_datagram_size}-byte datagrams; " \
                                "this connection sends #{MAXIMUM_SENT_DATAGRAM_BYTESIZE}-byte datagrams")
      end
      first_packet = PacketHeader.parse(first_datagram, short_header_connection_id_bytesize: local_connection_id.size)
      first_header = first_packet.header
      raise MalformedPacketError.new("the first packet is not a version 1 Initial") unless first_header.packet_type.initial?
      if first_header.destination_connection_id.size < MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE
        raise MalformedPacketError.new("the client's Destination Connection ID is under 8 bytes")
      end
      @local_connection_id = local_connection_id.dup
      @original_destination_connection_id = first_header.destination_connection_id.dup
      @peer_connection_id = first_header.source_connection_id.dup
      @created_at = now
      @last_activity_at = now
      @loss_detection = LossDetection.new(congestion_controller, max_sent_packet_records: @limits.max_sent_packet_records)
      @pacer = Pacer.new(max_datagram_size: MAXIMUM_SENT_DATAGRAM_BYTESIZE)
      @list_of_spaces = EncryptionLevel.values.map do |level|
        PacketNumberSpace.new(level, max_crypto_buffer_bytes: @limits.max_crypto_buffer_bytes,
          max_ack_ranges: @limits.max_ack_ranges)
      end
      @stream_multiplexer = StreamMultiplexer.new(@limits, @list_of_events)
      initial_keys = initial_keys_provider.initial_keys_for(first_header.destination_connection_id)
      @list_of_spaces[EncryptionLevel::Initial.value].install(initial_keys.read_protector, initial_keys.write_protector)
      @handshake_driver = yield ServerConnection.local_transport_parameters_for(@limits,
        original_destination_connection_id: @original_destination_connection_id,
        local_connection_id: @local_connection_id).encode
      receive_datagram(first_datagram, now)
    end

    # Returns the transport parameters this end advertises.
    def local_transport_parameters : TransportParameters
      ServerConnection.local_transport_parameters_for(@limits,
        original_destination_connection_id: @original_destination_connection_id,
        local_connection_id: @local_connection_id)
    end

    # :nodoc:
    def self.local_transport_parameters_for(limits : ConnectionLimits, *, original_destination_connection_id : Bytes,
                                            local_connection_id : Bytes) : TransportParameters
      datagram_frame_size = limits.max_datagram_frame_size
      TransportParameters.new(original_destination_connection_id: original_destination_connection_id,
        initial_source_connection_id: local_connection_id,
        max_idle_timeout_milliseconds: limits.max_idle_timeout.total_milliseconds.to_u64,
        max_udp_payload_size: limits.max_udp_payload_size.to_u64, initial_max_data: limits.initial_max_data,
        initial_max_stream_data_bidi_local: limits.initial_max_stream_data,
        initial_max_stream_data_bidi_remote: limits.initial_max_stream_data,
        initial_max_stream_data_uni: limits.initial_max_stream_data,
        initial_max_streams_bidi: limits.initial_max_streams_bidi,
        initial_max_streams_uni: limits.initial_max_streams_uni,
        active_connection_id_limit: limits.active_connection_id_limit.to_u64,
        disables_active_migration: true,
        max_datagram_frame_size: datagram_frame_size > 0 ? datagram_frame_size.to_u64 : nil)
    end

    # Returns the congestion controller that holds this connection's
    # ack-eliciting packets to its window.
    def congestion_controller : CongestionController
      @loss_detection.congestion_controller
    end

    # Returns the connection's RTT estimate (RFC 9002, section 5).
    def round_trip_time_estimator : RoundTripTimeEstimator
      @loss_detection.round_trip_time_estimator
    end

    # Returns the PTO backoff exponent, pto_count (RFC 9002, section 6.2.1).
    def probe_timeout_count : Int32
      @loss_detection.probe_timeout_count
    end

    # Returns the ECN counts the client last reported in *level* (RFC 9000,
    # section 13.4.1), nil before it reported any.
    def ecn_counts(level : EncryptionLevel) : EcnCounts?
      @loss_detection.ecn_counts(level)
    end

    # Returns what the connection has concluded about ECN on its path
    # (RFC 9000, section 13.4.2).
    def ecn_validation_outcome : EcnValidationOutcome
      @loss_detection.ecn_validation_outcome
    end

    # Returns the ALPN protocol the handshake chose, nil before.
    def alpn_protocol : String?
      @handshake_driver.alpn_protocol
    end

    # --- streams (RFC 9000, sections 2 to 4) ---

    # Opens the next server-initiated bidirectional stream and returns its
    # ID; nil before the handshake completes, after the connection closed,
    # or when the client's stream limit allows none (a STREAMS_BLOCKED then
    # goes out, section 4.6).
    def open_bidirectional_stream : UInt64?
      return nil unless @handshake_complete && !closing?
      @stream_multiplexer.open_stream(true)
    end

    # Opens the next server-initiated unidirectional stream, like
    # `open_bidirectional_stream`.
    def open_unidirectional_stream : UInt64?
      return nil unless @handshake_complete && !closing?
      @stream_multiplexer.open_stream(false)
    end

    # Queues *stream_data* to send on *stream_id*, and the end of the
    # stream with *ends_the_stream*. Returns false when the bytes are
    # dropped: the stream was reset (by the application or after the
    # client's STOP_SENDING), every byte was already acknowledged, or the
    # connection is closing. Raises `ArgumentError` for a stream this end
    # cannot send on or that was never opened, and for data after the end.
    def queue_stream_data(stream_id : UInt64, stream_data : Bytes, *, ends_the_stream : Bool = false) : Bool
      return false if closing?
      @stream_multiplexer.queue_stream_data(stream_id, stream_data, ends_the_stream)
    end

    # Tells the connection the application consumed *bytesize* more bytes
    # of *stream_id* (from `StreamDataReceived` events). The credit goes
    # back to the client in MAX_STREAM_DATA and MAX_DATA frames once more
    # than half a window is consumed (section 4.2). Raises `ArgumentError`
    # for a stream this end cannot receive on or that was never opened.
    def mark_stream_data_consumed(stream_id : UInt64, bytesize : Int) : Nil
      raise ArgumentError.new("bytesize must not be negative") if bytesize < 0
      @stream_multiplexer.mark_stream_data_consumed(stream_id, bytesize.to_u64)
    end

    # Resets the sending part of *stream_id* with the application error
    # code *error_code* (RESET_STREAM, section 19.4); queued bytes are
    # dropped. Returns false when it was already reset or fully
    # acknowledged.
    def reset_stream(stream_id : UInt64, error_code : UInt64) : Bool
      return false if closing?
      @stream_multiplexer.reset_stream(stream_id, error_code)
    end

    # Asks the client to stop sending on *stream_id* with the application
    # error code *error_code* (STOP_SENDING, section 19.5); bytes that
    # still arrive are discarded and their credit returned. Returns false
    # when the stream no longer receives data.
    def stop_sending(stream_id : UInt64, error_code : UInt64) : Bool
      return false if closing?
      @stream_multiplexer.stop_sending(stream_id, error_code)
    end

    # Queues a NEW_TOKEN frame carrying *token* (RFC 9000, section 19.7),
    # sent once the handshake completes and again if it is lost.
    def queue_new_token(token : Bytes) : Nil
      raise ArgumentError.new("a NEW_TOKEN token must not be empty") if token.empty?
      @list_of_new_tokens_to_send << token.dup
    end

    # Returns the number of streams open (not yet closed and forgotten).
    def open_stream_count : Int32
      @stream_multiplexer.open_stream_count
    end

    private def closing? : Bool
      @closed || !@pending_close_frame.nil?
    end

    # Takes one datagram from the client.
    def receive_datagram(bytes : Bytes, now : Time::Span) : Nil
      return if @closed || @pending_close_frame
      was_amplification_blocked = amplification_blocked?
      @bytes_received += bytes.size
      list_of_packets = PacketHeader.parse_list_of_coalesced_packets(bytes,
        short_header_connection_id_bytesize: @local_connection_id.size)
      list_of_packets.each do |packet|
        process_packet(packet, bytes.size, now)
        break if @closed || @pending_close_frame
      end
      process_early_one_rtt_packets(now)
      # RFC 9002, Appendix A.6: bytes that lift the anti-amplification
      # limit rearm the PTO, and a PTO that would have expired while the
      # limit held runs now.
      run_loss_detection_timer(now) if was_amplification_blocked && !amplification_blocked?
      # An acknowledgment or a loss may have changed the pacing rate; the
      # pacing deadline takes it now, not at the next send opportunity.
      refill_pacer(now)
    rescue error : TransportError
      close_for_local_error(ConnectionCloseFrame.for_transport_error(error))
    rescue failure : HandshakeFailure
      close_for_local_error(ConnectionCloseFrame.new(failure.transport_error_code,
        "TLS alert #{failure.alert}".to_slice, offending_frame_type: 0x06_u64))
    end

    # Yields each datagram ready to send, then returns.
    def each_datagram_to_send(now : Time::Span, & : Bytes ->) : Nil
      until @closed
        datagram = build_datagram(now)
        break unless datagram
        @bytes_sent += datagram.size
        yield datagram
        # CONNECTION_CLOSE goes out once; the connection is then closed.
        break if @pending_close_frame
      end
      if @pending_close_frame
        @closed = true
        wipe_handshake_driver
        return
      end
      # RFC 9002, section 7.8: stopping for lack of data while the window
      # still has room leaves it underused, and it must not grow then. Data
      # the pacer holds counts as waiting. Data held back only by the
      # sent-packet record bound does not: like a flow-control limit, the
      # bound keeps the window from being used. A window without room for
      # one more full datagram is in use, however few bytes it has left.
      congestion_controller.application_limited = !has_ack_eliciting_data_with_room_for_a_record? &&
                                                  congestion_controller.can_send?(maximum_datagram_bytesize)
      @probe_datagrams_owed = 0
      # The packet entering recovery allows goes at the first send
      # opportunity after the congestion event or not at all (RFC 9002,
      # Appendix B.6).
      congestion_controller.end_recovery_packet_allowance
    end

    # Returns and forgets the events since the last call.
    def take_list_of_events : Array(Event)
      # The stream multiplexer appends to the same list, so it is emptied
      # in place rather than replaced.
      list_of_events = @list_of_events.dup
      @list_of_events.clear
      list_of_events
    end

    # Returns when `handle_deadline` must next be called, nil when no timer
    # is needed.
    def next_deadline : Time::Span?
      return nil if @closed
      list_of_deadlines = [] of Time::Span
      list_of_deadlines << @created_at + @limits.handshake_timeout unless @handshake_complete
      if idle_timeout = effective_idle_timeout
        list_of_deadlines << @last_activity_at + idle_timeout
      end
      if loss_detection_deadline = @loss_detection.loss_detection_deadline(does_the_amplification_limit_block_sending: amplification_blocked?)
        list_of_deadlines << loss_detection_deadline
      end
      if pacing_deadline = next_pacing_deadline
        list_of_deadlines << pacing_deadline
      end
      list_of_deadlines.min?
    end

    # Runs the timers due at *now*: the handshake and idle timeouts (the
    # connection closes silently) and the loss detection timer (packets
    # lost by the time threshold have their frames queued again; a PTO
    # queues one or two probe packets), then refills the pacer at the new
    # rate; the next `each_datagram_to_send` sends what the pacer held back.
    def handle_deadline(now : Time::Span) : Nil
      return if @closed
      if !@handshake_complete && now >= @created_at + @limits.handshake_timeout
        close_silently("handshake timeout")
        return
      end
      idle_timeout = effective_idle_timeout
      if idle_timeout && now >= @last_activity_at + idle_timeout
        close_silently("idle timeout")
        return
      end
      run_loss_detection_timer(now)
      refill_pacer(now)
    end

    # RFC 9000, section 10.1: the smaller of the two endpoints' nonzero
    # max_idle_timeout values, raised to at least three times the current
    # PTO (without backoff), so a slow path never idles out between a packet
    # and its probe. Nil when neither endpoint set one.
    private def effective_idle_timeout : Time::Span?
      local_timeout = @limits.max_idle_timeout
      peer_milliseconds = @peer_transport_parameters.try(&.max_idle_timeout_milliseconds) || 0_u64
      peer_timeout = peer_milliseconds.to_i64.milliseconds
      list_of_timeouts = [local_timeout, peer_timeout].select(&.positive?)
      negotiated_timeout = list_of_timeouts.min?
      return nil unless negotiated_timeout
      {negotiated_timeout, @loss_detection.current_probe_timeout * 3}.max
    end

    # Returns when the pacer lets the next ack-eliciting datagram go, when
    # one waits for it alone (not for the window or a record).
    private def next_pacing_deadline : Time::Span?
      return nil if @pending_close_frame || amplification_blocked?
      # Data held back by the sent-packet record bound waits for an
      # acknowledgment, not for the pacer.
      return nil unless has_ack_eliciting_data_with_room_for_a_record?
      return nil unless congestion_controller.can_send?(maximum_datagram_bytesize)
      @pacer.time_when_bucket_holds(maximum_datagram_bytesize)
    end

    # Brings the pacer up to *now* at the current pacing rate (RFC 9002,
    # section 7.7).
    private def refill_pacer(now : Time::Span) : Nil
      @pacer.refill_bucket_until(now, pacing_rate)
    end

    # RFC 9002, Appendix A.9, with section 6.2.2.1's rule that no PTO is
    # armed while the anti-amplification limit blocks sending.
    private def run_loss_detection_timer(now : Time::Span) : Nil
      expired_timer = @loss_detection.handle_loss_detection_timeout(now,
        does_the_amplification_limit_block_sending: amplification_blocked?)
      return unless expired_timer
      if expired_timer.has_the_probe_timeout_expired?
        prepare_probe_packets(expired_timer.level)
      else
        requeue_frames_of_lost_packets(expired_timer.level, expired_timer.list_of_lost_packets)
      end
    end

    # RFC 9002, section 6.2.4: one or two ack-eliciting probe packets in
    # the space whose PTO expired, coalescing the other spaces with
    # ack-eliciting packets in flight. Data waiting to be sent goes first;
    # without any, the frames of the space's unacknowledged packets are
    # sent again (those packets stay in flight), and without those, a PING.
    private def prepare_probe_packets(probe_level : EncryptionLevel) : Nil
      @probe_datagrams_owed = PROBE_DATAGRAMS_PER_TIMEOUT
      EncryptionLevel.each do |level|
        next unless level == probe_level || @loss_detection.has_ack_eliciting_packets_in_flight?(level)
        space = space_for(level)
        next unless space.write_protector
        unless has_ack_eliciting_data_waiting_in?(level)
          requeue_frames_of_lost_packets(level, @loss_detection.list_of_unacknowledged_packets(level))
        end
        space.has_a_probe_ping_waiting = true unless has_ack_eliciting_data_waiting_in?(level)
      end
    end

    # RFC 9000, section 13.3: the frames of a lost packet are sent again as
    # new frames in new packets, never the packet itself; an ACK frame is
    # never resent (each packet carries the current acknowledgment state).
    # Stream bytes are not resent once the stream is reset, a lost MAX_*
    # frame sends the current limit, and a lost blocked signal goes again
    # only while still blocked at its limit.
    private def requeue_frames_of_lost_packets(level : EncryptionLevel, list_of_lost_packets : Array(SentPacket)) : Nil
      space = space_for(level)
      list_of_lost_packets.each do |lost_packet|
        lost_packet.list_of_sent_frames.each do |sent_frame|
          if sent_frame.is_a?(SentCryptoRange)
            space.queue_crypto_range_to_resend(sent_frame.offset, sent_frame.length)
          elsif sent_frame.is_a?(SentHandshakeDone)
            @handshake_done_pending = true unless @handshake_done_acknowledged
          elsif sent_frame.is_a?(SentStreamRange)
            @stream_multiplexer.on_stream_range_lost(sent_frame.stream_id, sent_frame.offset, sent_frame.length,
              sent_frame.carried_the_fin?)
          elsif sent_frame.is_a?(SentResetStream)
            @stream_multiplexer.on_reset_stream_lost(sent_frame.stream_id)
          elsif sent_frame.is_a?(SentStopSending)
            @stream_multiplexer.on_stop_sending_lost(sent_frame.stream_id)
          elsif sent_frame.is_a?(SentMaxData)
            @stream_multiplexer.on_max_data_lost(sent_frame.maximum_data)
          elsif sent_frame.is_a?(SentMaxStreamData)
            @stream_multiplexer.on_max_stream_data_lost(sent_frame.stream_id, sent_frame.maximum_stream_data)
          elsif sent_frame.is_a?(SentMaxStreams)
            @stream_multiplexer.on_max_streams_lost(sent_frame.for_bidirectional_streams?, sent_frame.maximum_streams)
          elsif sent_frame.is_a?(SentDataBlocked)
            @stream_multiplexer.on_data_blocked_lost(sent_frame.maximum_data)
          elsif sent_frame.is_a?(SentStreamDataBlocked)
            @stream_multiplexer.on_stream_data_blocked_lost(sent_frame.stream_id, sent_frame.maximum_stream_data)
          elsif sent_frame.is_a?(SentStreamsBlocked)
            @stream_multiplexer.on_streams_blocked_lost(sent_frame.for_bidirectional_streams?, sent_frame.maximum_streams)
          elsif sent_frame.is_a?(SentNewToken)
            @list_of_new_tokens_to_send << sent_frame.token
          end
          # NEW_CONNECTION_ID and RETIRE_CONNECTION_ID records get their
          # branches here (sent again with the same sequence number).
        end
      end
    end

    # Forgets what acknowledged packets carried, so a copy queued by a probe
    # is not sent after the original arrived.
    private def forget_frames_of_acknowledged_packets(level : EncryptionLevel,
                                                      list_of_acknowledged_packets : Array(SentPacket)) : Nil
      space = space_for(level)
      list_of_acknowledged_packets.each do |acknowledged_packet|
        acknowledged_packet.list_of_sent_frames.each do |sent_frame|
          if sent_frame.is_a?(SentCryptoRange)
            space.forget_acknowledged_crypto_range(sent_frame.offset, sent_frame.length)
          elsif sent_frame.is_a?(SentHandshakeDone)
            @handshake_done_acknowledged = true
            @handshake_done_pending = false
          elsif sent_frame.is_a?(SentStreamRange)
            @stream_multiplexer.on_stream_range_acknowledged(sent_frame.stream_id, sent_frame.offset, sent_frame.length,
              sent_frame.carried_the_fin?)
          elsif sent_frame.is_a?(SentResetStream)
            @stream_multiplexer.on_reset_stream_acknowledged(sent_frame.stream_id)
          end
          # The other records (STOP_SENDING, MAX_*, the blocked signals,
          # NEW_TOKEN) need nothing on acknowledgment: their state already
          # moved on when they were sent. NEW_CONNECTION_ID and
          # RETIRE_CONNECTION_ID records get their branches here.
        end
      end
    end

    # Returns true when some space has ack-eliciting frames waiting to be
    # sent and room under the sent-packet record bound for the packet that
    # would carry them.
    private def has_ack_eliciting_data_with_room_for_a_record? : Bool
      EncryptionLevel.values.any? do |level|
        has_ack_eliciting_data_waiting_in?(level) && @loss_detection.has_room_for_an_ack_eliciting_packet?(level)
      end
    end

    private def has_ack_eliciting_data_waiting_in?(level : EncryptionLevel) : Bool
      space = space_for(level)
      return false unless space.write_protector
      return true if space.has_crypto_data_to_send? || space.has_a_probe_ping_waiting?
      return false unless level.application?
      return true if @handshake_done_pending
      # Stream bytes held back only by the client's credit do not count:
      # like an empty send buffer, they leave the window underused (RFC
      # 9002, section 7.8). The blocked signal they raise does count.
      @handshake_complete && (@stream_multiplexer.has_frames_to_send? || !@list_of_new_tokens_to_send.empty?)
    end

    private def amplification_blocked? : Bool
      !@address_validated && datagram_budget < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
    end

    private def space_for(level : EncryptionLevel) : PacketNumberSpace
      @list_of_spaces[level.value]
    end

    private def close_silently(reason : String) : Nil
      @closed = true
      wipe_handshake_driver
      @list_of_events << ConnectionClosed.new(TransportErrorCode::NoError.value, reason, closed_by_peer: false)
    end

    private def wipe_handshake_driver : Nil
      return if @handshake_driver_wiped
      @handshake_driver_wiped = true
      @handshake_driver.wipe
    end

    private def close_for_local_error(close_frame : ConnectionCloseFrame) : Nil
      return if @closed || @pending_close_frame
      @pending_close_frame = close_frame
      @list_of_events << ConnectionClosed.new(close_frame.error_code, String.new(close_frame.reason_phrase),
        closed_by_peer: false)
    end

    # --- receiving ---

    private def process_packet(packet : ParsedPacket, datagram_bytesize : Int32, now : Time::Span) : Nil
      header = packet.header
      level = header.packet_type.encryption_level
      return unless level
      if header.packet_type.one_rtt?
        return unless header.destination_connection_id == @local_connection_id
      else
        return unless header.destination_connection_id == @local_connection_id ||
                      header.destination_connection_id == @original_destination_connection_id
      end
      # RFC 9000, section 14.1: an Initial in a datagram under 1,200 bytes is discarded.
      return if header.packet_type.initial? && datagram_bytesize < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
      if header.packet_type.one_rtt? && !@handshake_complete
        if @list_of_early_one_rtt_packets.size < @limits.max_buffered_early_one_rtt_packets
          @list_of_early_one_rtt_packets << packet.bytes.dup
        end
        return
      end
      space = space_for(level)
      read_protector = space.read_protector
      return unless read_protector
      opened_packet = open_packet(packet, read_protector, space)
      return unless opened_packet
      packet_number, unprotected_header, payload = opened_packet
      return if space.already_received?(packet_number)
      if unprotected_header.reserved_bits != 0
        raise TransportError.new("reserved header bits are set", TransportErrorCode::ProtocolViolation)
      end
      @last_activity_at = now
      if level.handshake? && !@address_validated
        # RFC 9000, section 8.1, and RFC 9001, section 4.9.1.
        @address_validated = true
        discard_packet_number_space(EncryptionLevel::Initial)
      end
      ack_eliciting = false
      FrameParser.each_frame(payload, header.packet_type) do |frame|
        ack_eliciting ||= frame.ack_eliciting?
        process_frame(frame, level, now)
        break if @closed
      end
      space.record_received(packet_number, now, ack_eliciting)
    end

    # Removes header protection and opens the payload; returns nil when the
    # packet is too short to sample or fails authentication.
    private def open_packet(packet : ParsedPacket, read_protector : PacketProtector,
                            space : PacketNumberSpace) : {UInt64, PacketHeader, Bytes}?
      packet_number_offset = packet.packet_number_offset
      sample_offset = packet_number_offset + 4
      return nil if sample_offset + HEADER_PROTECTION_SAMPLE_BYTESIZE > packet.bytesize
      mask = @header_protection_mask
      read_protector.header_protection_mask(packet.bytes[sample_offset, HEADER_PROTECTION_SAMPLE_BYTESIZE], into: mask)
      header = packet.header
      first_byte_mask = header.long_header? ? 0x0f_u8 : 0x1f_u8
      first_byte = header.first_byte ^ (mask[0] & first_byte_mask)
      packet_number_bytesize = (first_byte & 0x03_u8).to_i32 + 1
      associated_data = packet.bytes[0, packet_number_offset + packet_number_bytesize].dup
      associated_data[0] = first_byte
      packet_number_bytesize.times do |index|
        associated_data[packet_number_offset + index] ^= mask[1 + index]
      end
      truncated_packet_number = PacketNumber.read_truncated(associated_data[packet_number_offset, packet_number_bytesize])
      packet_number = PacketNumber.decode(truncated_packet_number, packet_number_bytesize,
        space.largest_received_packet_number)
      ciphertext_and_tag = packet.bytes[(packet_number_offset + packet_number_bytesize)..]
      payload = read_protector.open(packet_number, associated_data, ciphertext_and_tag)
      return nil unless payload
      {packet_number, header.with_first_byte(first_byte), payload}
    end

    private def process_frame(frame : Frame, level : EncryptionLevel, now : Time::Span) : Nil
      return if @closed || @pending_close_frame
      space = space_for(level)
      if frame.is_a?(CryptoFrame)
        space.crypto_stream_reassembly.receive(frame.offset, frame.crypto_data) do |contiguous_bytes|
          @handshake_driver.receive_crypto_data(level, contiguous_bytes)
          collect_handshake_output
        end
      elsif frame.is_a?(AckFrame)
        space.verify_only_sent_packets_are_acknowledged(frame)
        acknowledgment_result = @loss_detection.process_acknowledgment(level, frame, decoded_ack_delay(frame), now)
        forget_frames_of_acknowledged_packets(level, acknowledgment_result.list_of_newly_acknowledged_packets)
        requeue_frames_of_lost_packets(level, acknowledgment_result.list_of_lost_packets)
      elsif frame.is_a?(ConnectionCloseFrame)
        @closed = true
        wipe_handshake_driver
        @list_of_events << ConnectionClosed.new(frame.error_code, String.new(frame.reason_phrase).scrub,
          closed_by_peer: true, application_error: frame.application_error?)
      elsif frame.is_a?(HandshakeDoneFrame) || frame.is_a?(NewTokenFrame)
        # RFC 9000, sections 19.7 and 19.20: only a server sends these.
        raise TransportError.new("a client sent frame type 0x#{frame.frame_type.to_s(16)}",
          TransportErrorCode::ProtocolViolation, frame.frame_type)
      elsif StreamMultiplexer.processes?(frame)
        @stream_multiplexer.receive_frame(frame)
      elsif frame.is_a?(DatagramFrame)
        # RFC 9221, section 3.
        maximum = @limits.max_datagram_frame_size
        if maximum == 0 || frame.bytesize > maximum
          raise TransportError.new("a DATAGRAM frame was not negotiated or is too large",
            TransportErrorCode::ProtocolViolation, frame.frame_type)
        end
      end
    end

    # Returns the ACK Delay of *ack_frame* as a span, scaled by the peer's
    # ack_delay_exponent (RFC 9000, section 19.3).
    private def decoded_ack_delay(ack_frame : AckFrame) : Time::Span
      scaled_microseconds = {ack_frame.ack_delay, MAXIMUM_ACK_DELAY_MICROSECONDS >> @peer_ack_delay_exponent}.min << @peer_ack_delay_exponent
      Time::Span.new(nanoseconds: scaled_microseconds.to_i64 * 1_000)
    end

    # Drops a space's keys and its loss recovery state (RFC 9001, section
    # 4.9, and RFC 9002, section 6.4).
    private def discard_packet_number_space(level : EncryptionLevel) : Nil
      space_for(level).discard
      @loss_detection.discard_packet_number_space(level)
    end

    # Moves what the handshake produced into the connection: CRYPTO data to
    # send, installed keys, the client's transport parameters, completion.
    private def collect_handshake_output : Nil
      EncryptionLevel.each do |level|
        crypto_data = @handshake_driver.take_crypto_data_to_send(level)
        space_for(level).queue_crypto_data(crypto_data) unless crypto_data.empty?
      end
      @handshake_driver.take_list_of_installed_keys.each do |keys|
        space_for(keys.level).install(keys.read_protector, keys.write_protector)
      end
      if @peer_transport_parameters.nil?
        if encoded_parameters = @handshake_driver.peer_transport_parameters
          accept_peer_transport_parameters(encoded_parameters)
        end
      end
      complete_handshake if !@handshake_complete && @handshake_driver.complete?
    end

    private def accept_peer_transport_parameters(encoded_parameters : Bytes) : Nil
      parameters = TransportParameters.decode(encoded_parameters, sent_by: Role::Client)
      # RFC 9000, section 7.3: the client's initial_source_connection_id must
      # match the Source Connection ID of its Initial packets.
      unless parameters.initial_source_connection_id == @peer_connection_id
        raise TransportError.new("initial_source_connection_id does not match the client's Source Connection ID",
          TransportErrorCode::TransportParameterError)
      end
      @peer_transport_parameters = parameters
      # RFC 9002, sections 5.3 and 6.2.1: the peer's max_ack_delay caps its
      # reported delays and adds to the Application Data PTO.
      @loss_detection.peer_max_ack_delay = parameters.max_ack_delay_milliseconds.to_i64.milliseconds
      @peer_ack_delay_exponent = parameters.ack_delay_exponent.to_i32
      @stream_multiplexer.accept_peer_transport_parameters(parameters)
    end

    private def complete_handshake : Nil
      unless @peer_transport_parameters
        raise TransportError.new("the handshake completed without the client's transport parameters",
          TransportErrorCode::TransportParameterError)
      end
      @handshake_complete = true
      @handshake_done_pending = true
      @address_validated = true
      # RFC 9001, section 4.9.2: a server confirms the handshake when it
      # completes, and then discards its Handshake keys.
      discard_packet_number_space(EncryptionLevel::Initial)
      discard_packet_number_space(EncryptionLevel::Handshake)
      @loss_detection.confirm_handshake
      @list_of_events << HandshakeCompleted.new(@handshake_driver.alpn_protocol)
    end

    private def process_early_one_rtt_packets(now : Time::Span) : Nil
      return unless @handshake_complete
      until @list_of_early_one_rtt_packets.empty? || @closed || @pending_close_frame
        packet_bytes = @list_of_early_one_rtt_packets.shift
        list_of_packets = PacketHeader.parse_list_of_coalesced_packets(packet_bytes,
          short_header_connection_id_bytesize: @local_connection_id.size)
        list_of_packets.each { |packet| process_packet(packet, packet_bytes.size, now) }
      end
    end

    # --- sending ---

    private def maximum_datagram_bytesize : Int32
      peer_maximum = @peer_transport_parameters.try(&.max_udp_payload_size) || TransportParameters::DEFAULT_MAX_UDP_PAYLOAD_SIZE
      Math.min(MAXIMUM_SENT_DATAGRAM_BYTESIZE.to_u64, peer_maximum).to_i32
    end

    # Returns the bytes this end may still send before the client's address
    # is validated (RFC 9000, section 8.1), or the datagram maximum after.
    private def datagram_budget : Int32
      maximum = maximum_datagram_bytesize
      return maximum if @address_validated
      allowance = @bytes_received * 3 - @bytes_sent
      Math.min(maximum.to_i64, allowance).to_i32
    end

    private record PacketPlan, level : EncryptionLevel, packet_number : UInt64, packet_number_bytesize : Int32,
      list_of_frames : Array(Frame)

    private def build_datagram(now : Time::Span) : Bytes?
      budget = datagram_budget
      return nil if budget <= 0
      does_this_datagram_probe = @probe_datagrams_owed > 0
      # Ack-eliciting frames wait for the window and the pacer, except in
      # a probe (RFC 9002, sections 7, 7.5 and 7.7). The one packet entering
      # recovery allows goes past a full window, never past the pacer. ACK
      # and CONNECTION_CLOSE never wait.
      does_the_window_have_room = congestion_controller.can_send?(maximum_datagram_bytesize)
      refill_pacer(now)
      does_the_pacer_allow_a_datagram = @pacer.time_when_bucket_holds(maximum_datagram_bytesize).nil?
      # A probe goes on the PTO's allowance, not on recovery's.
      does_this_datagram_use_the_recovery_allowance = !does_this_datagram_probe && !does_the_window_have_room &&
                                                      does_the_pacer_allow_a_datagram &&
                                                      congestion_controller.has_a_recovery_packet_allowance?
      can_this_datagram_carry_ack_eliciting_frames = does_this_datagram_probe ||
                                                     (does_the_window_have_room && does_the_pacer_allow_a_datagram) ||
                                                     does_this_datagram_use_the_recovery_allowance
      list_of_plans = [] of PacketPlan
      used_bytesize = 0
      EncryptionLevel.each do |level|
        space = space_for(level)
        write_protector = space.write_protector
        next unless write_protector
        # A datagram with an Initial packet is padded to 1,200 bytes, so one
        # goes out only when the budget has room for that.
        next if level.initial? && budget < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        packet_number = space.next_packet_number
        packet_number_bytesize = PacketNumber.bytesize_to_send(packet_number,
          @loss_detection.largest_acknowledged_packet_number(level))
        overhead = packet_overhead_bytesize(level, packet_number_bytesize, write_protector)
        room = budget - used_bytesize - overhead
        next if room < 1
        can_this_packet_carry_ack_eliciting_frames = can_this_datagram_carry_ack_eliciting_frames &&
                                                     (does_this_datagram_probe || @loss_detection.has_room_for_an_ack_eliciting_packet?(level))
        plan = plan_packet(level, space, packet_number, packet_number_bytesize, room, now, can_this_packet_carry_ack_eliciting_frames)
        next unless plan
        list_of_plans << plan
        used_bytesize += overhead + Math.max(plan.list_of_frames.sum(&.bytesize), minimum_payload_bytesize(packet_number_bytesize, write_protector))
      end
      return nil if list_of_plans.empty?
      # RFC 9000, section 14.1: a datagram with an ack-eliciting Initial
      # packet is padded to 1,200 bytes.
      carries_ack_eliciting_initial = list_of_plans.any? { |plan| plan.level.initial? && plan.list_of_frames.any?(&.ack_eliciting?) }
      target_bytesize = carries_ack_eliciting_initial ? MINIMUM_INITIAL_DATAGRAM_BYTESIZE : 0
      datagram = IO::Memory.new(maximum_datagram_bytesize)
      list_of_plans.each_with_index do |plan, index|
        padding_bytesize = index == list_of_plans.size - 1 ? Math.max(target_bytesize - used_bytesize, 0) : 0
        write_packet(datagram, plan, padding_bytesize, now)
      end
      does_this_datagram_elicit_an_acknowledgment = list_of_plans.any? { |plan| plan.list_of_frames.any?(&.ack_eliciting?) }
      if does_this_datagram_elicit_an_acknowledgment
        @pacer.record_packet_sent(datagram.size, now, pacing_rate)
        @probe_datagrams_owed -= 1 if does_this_datagram_probe
        congestion_controller.end_recovery_packet_allowance if does_this_datagram_use_the_recovery_allowance
      end
      datagram.to_slice
    end

    private def pacing_rate : Float64
      congestion_controller.pacing_rate_in_bytes_per_second(round_trip_time_estimator.smoothed_round_trip_time)
    end

    private def minimum_payload_bytesize(packet_number_bytesize : Int32, write_protector : PacketProtector) : Int32
      MINIMUM_SAMPLED_BYTESIZE + HEADER_PROTECTION_SAMPLE_BYTESIZE - write_protector.tag_bytesize - packet_number_bytesize
    end

    private def packet_overhead_bytesize(level : EncryptionLevel, packet_number_bytesize : Int32,
                                         write_protector : PacketProtector) : Int32
      header_bytesize = if level.application?
                          1 + @peer_connection_id.size
                        else
                          # First byte, version, both connection IDs with their
                          # lengths, a 2-byte Length field; an empty token on
                          # Initial packets.
                          1 + 4 + 1 + @peer_connection_id.size + 1 + @local_connection_id.size + 2 +
                            (level.initial? ? 1 : 0)
                        end
      header_bytesize + packet_number_bytesize + write_protector.tag_bytesize
    end

    # Chooses the frames of one packet within *room* bytes of payload: the
    # pending CONNECTION_CLOSE alone, or the current ACK frame and, when
    # *can_this_packet_carry_ack_eliciting_frames*, HANDSHAKE_DONE, CRYPTO data (data
    # waiting to be resent first), then in 1-RTT packets after the handshake
    # NEW_TOKEN, the stream and flow-control frames and STREAM data filling
    # the packet to the byte, and last a probe's PING.
    private def plan_packet(level : EncryptionLevel, space : PacketNumberSpace, packet_number : UInt64,
                            packet_number_bytesize : Int32, room : Int32, now : Time::Span,
                            can_this_packet_carry_ack_eliciting_frames : Bool) : PacketPlan?
      list_of_frames = [] of Frame
      remaining = room
      if close_frame = @pending_close_frame
        # Only a transport CONNECTION_CLOSE (0x1c) may go in every level.
        return nil if close_frame.bytesize > remaining
        list_of_frames << close_frame
        return PacketPlan.new(level, packet_number, packet_number_bytesize, list_of_frames)
      end
      if space.acknowledgment_pending?
        if ack_frame = space.take_ack_frame(now, ACK_DELAY_EXPONENT)
          if ack_frame.bytesize <= remaining
            list_of_frames << ack_frame
            remaining -= ack_frame.bytesize
          end
        end
      end
      if can_this_packet_carry_ack_eliciting_frames
        if level.application? && @handshake_done_pending && remaining >= 1
          list_of_frames << HandshakeDoneFrame.new
          remaining -= 1
          @handshake_done_pending = false
        end
        while remaining > 0 && space.has_crypto_data_to_send?
          crypto_frame = space.take_crypto_frame(remaining)
          break unless crypto_frame
          list_of_frames << crypto_frame
          remaining -= crypto_frame.bytesize
        end
        if level.application? && @handshake_complete
          remaining -= append_new_token_frames(list_of_frames, remaining)
          # After the handshake no Initial packet shares the datagram, so
          # nothing pads this packet past its frames, and a STREAM frame that
          # fills the room may run to its end without a Length field.
          remaining -= @stream_multiplexer.append_frames_to_send(list_of_frames, remaining, may_omit_the_length_field: true)
        end
        if space.has_a_probe_ping_waiting? && remaining >= 1
          list_of_frames << PingFrame.new unless list_of_frames.any?(&.ack_eliciting?)
          space.has_a_probe_ping_waiting = false
        end
      end
      return nil if list_of_frames.empty?
      PacketPlan.new(level, packet_number, packet_number_bytesize, list_of_frames)
    end

    # Appends the NEW_TOKEN frames that fit in *room*; returns the bytes used.
    private def append_new_token_frames(list_of_frames : Array(Frame), room : Int32) : Int32
      used_bytesize = 0
      until @list_of_new_tokens_to_send.empty?
        new_token_frame = NewTokenFrame.new(@list_of_new_tokens_to_send.first)
        break if new_token_frame.bytesize > room - used_bytesize
        @list_of_new_tokens_to_send.shift
        list_of_frames << new_token_frame
        used_bytesize += new_token_frame.bytesize
      end
      used_bytesize
    end

    private def write_packet(datagram : IO::Memory, plan : PacketPlan, padding_bytesize : Int32, now : Time::Span) : Nil
      space = space_for(plan.level)
      write_protector = space.write_protector
      raise ArgumentError.new("no write keys for #{plan.level}") unless write_protector
      payload = IO::Memory.new
      plan.list_of_frames.each(&.write(payload))
      # Header protection samples 16 bytes starting 4 bytes after the start
      # of the packet number.
      sample_padding = minimum_payload_bytesize(plan.packet_number_bytesize, write_protector) - payload.size
      padding_bytesize = Math.max(padding_bytesize, sample_padding)
      padding_bytesize.times { payload.write_byte(0_u8) }
      # RFC 9002, section 2: any PADDING frame puts the packet in flight.
      has_padding_frames = padding_bytesize > 0
      plaintext = payload.to_slice
      header = if plan.level.application?
                 PacketHeader.short(destination_connection_id: @peer_connection_id,
                   packet_number_bytesize: plan.packet_number_bytesize)
               else
                 packet_type = plan.level.initial? ? PacketType::Initial : PacketType::Handshake
                 PacketHeader.long(packet_type, destination_connection_id: @peer_connection_id,
                   source_connection_id: @local_connection_id, packet_number_bytesize: plan.packet_number_bytesize,
                   length: (plan.packet_number_bytesize + plaintext.size + write_protector.tag_bytesize).to_u64)
               end
      header_io = IO::Memory.new
      header.write(header_io, length_field_bytesize: plan.level.application? ? nil : 2)
      packet_number_offset = header_io.size
      PacketNumber.write(header_io, plan.packet_number, plan.packet_number_bytesize)
      associated_data = header_io.to_slice
      sealed = write_protector.seal(plan.packet_number, associated_data, plaintext)
      packet = Bytes.new(associated_data.size + sealed.size)
      packet.copy_from(associated_data)
      packet[associated_data.size, sealed.size].copy_from(sealed)
      mask = @header_protection_mask
      write_protector.header_protection_mask(packet[packet_number_offset + 4, HEADER_PROTECTION_SAMPLE_BYTESIZE], into: mask)
      packet[0] ^= mask[0] & (header.long_header? ? 0x0f_u8 : 0x1f_u8)
      plan.packet_number_bytesize.times { |index| packet[packet_number_offset + index] ^= mask[1 + index] }
      datagram.write(packet)
      record_packet_sent(space, plan, packet.size, has_padding_frames, now)
    end

    private def record_packet_sent(space : PacketNumberSpace, plan : PacketPlan, packet_bytesize : Int32,
                                   has_padding_frames : Bool, now : Time::Span) : Nil
      ack_eliciting = plan.list_of_frames.any?(&.ack_eliciting?)
      list_of_sent_frames = [] of SentFrame
      plan.list_of_frames.each do |frame|
        if sent_frame = SentFrame.for(frame)
          list_of_sent_frames << sent_frame
        end
      end
      space.record_sent(plan.packet_number)
      in_flight = SentPacket.counts_toward_bytes_in_flight?(has_ack_eliciting_frames: ack_eliciting,
        has_padding_frames: has_padding_frames)
      sent_packet = SentPacket.new(plan.packet_number, now, packet_bytesize, ack_eliciting: ack_eliciting,
        in_flight: in_flight, list_of_sent_frames: list_of_sent_frames)
      @loss_detection.record_packet_sent(plan.level, sent_packet)
      @last_activity_at = now if ack_eliciting
    end
  end
end
