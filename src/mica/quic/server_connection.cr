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
  # - sends CRYPTO data again when it is not acknowledged within a fixed
  #   probe timeout (three times an initial RTT of 333 ms; RFC 9002's full
  #   loss recovery is a later step), and closes silently at the idle or
  #   handshake timeout.
  #
  # 1-RTT frames other than ACK, CRYPTO and CONNECTION_CLOSE are parsed and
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
  # connection.take_list_of_events
  # ```
  class ServerConnection
    # The RTT assumed before any is measured (RFC 9002, section 6.2.2).
    INITIAL_ROUND_TRIP_TIME = 333.milliseconds

    # How long a CRYPTO or HANDSHAKE_DONE frame waits for its
    # acknowledgment before it is sent again.
    PROBE_TIMEOUT = INITIAL_ROUND_TRIP_TIME * 3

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
    @last_ack_eliciting_sent_at : Time::Span? = nil
    @handshake_done_pending = false
    @pending_close_frame : ConnectionCloseFrame? = nil
    @list_of_early_one_rtt_packets = [] of Bytes
    @header_protection_mask = Bytes.new(5)
    @handshake_driver_wiped = false

    # Starts a connection from the client's first datagram, which must hold
    # a version 1 Initial packet with a Destination Connection ID of at
    # least 8 bytes in a datagram of at least 1,200 bytes; otherwise raises
    # `MalformedPacketError` and the caller drops the datagram.
    #
    # *initial_keys_provider* derives the Initial keys. The block receives
    # this end's encoded transport parameters (with
    # original_destination_connection_id and initial_source_connection_id,
    # RFC 9000 section 7.3) and returns the `HandshakeDriver` to use; the
    # first datagram is then processed.
    def initialize(first_datagram : Bytes, *, @limits : ConnectionLimits, now : Time::Span, local_connection_id : Bytes,
                   initial_keys_provider : InitialKeysProvider, & : Bytes -> HandshakeDriver)
      if first_datagram.size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
        raise MalformedPacketError.new("a client's first datagram is #{first_datagram.size} bytes, under 1200")
      end
      unless 1 <= local_connection_id.size <= MAXIMUM_CONNECTION_ID_BYTESIZE
        raise ArgumentError.new("a server's connection ID is 1 to 20 bytes")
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
      @list_of_spaces = EncryptionLevel.values.map do |level|
        PacketNumberSpace.new(level, max_crypto_buffer_bytes: @limits.max_crypto_buffer_bytes,
          max_ack_ranges: @limits.max_ack_ranges)
      end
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

    # Returns the ALPN protocol the handshake chose, nil before.
    def alpn_protocol : String?
      @handshake_driver.alpn_protocol
    end

    # Takes one datagram from the client.
    def receive_datagram(bytes : Bytes, now : Time::Span) : Nil
      return if @closed || @pending_close_frame
      was_amplification_blocked = amplification_blocked?
      @bytes_received += bytes.size
      @last_ack_eliciting_sent_at = now if was_amplification_blocked && @last_ack_eliciting_sent_at
      list_of_packets = PacketHeader.parse_list_of_coalesced_packets(bytes,
        short_header_connection_id_bytesize: @local_connection_id.size)
      list_of_packets.each do |packet|
        process_packet(packet, bytes.size, now)
        break if @closed || @pending_close_frame
      end
      process_early_one_rtt_packets(now)
    rescue error : TransportError
      close_for_local_error(ConnectionCloseFrame.for_transport_error(error))
    rescue failure : HandshakeFailure
      close_for_local_error(ConnectionCloseFrame.new(TransportErrorCode.crypto_error(failure.alert).value,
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
      end
    end

    # Returns and forgets the events since the last call.
    def take_list_of_events : Array(Event)
      list_of_events = @list_of_events
      @list_of_events = [] of Event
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
      if probe_deadline = next_probe_deadline
        list_of_deadlines << probe_deadline
      end
      list_of_deadlines.min?
    end

    # Runs the timers due at *now*: the handshake and idle timeouts (the
    # connection closes silently) and the probe timeout (unacknowledged
    # CRYPTO data and HANDSHAKE_DONE are queued again).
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
      probe_deadline = next_probe_deadline
      if probe_deadline && now >= probe_deadline
        @list_of_spaces.each do |space|
          @handshake_done_pending = true if space.requeue_unacknowledged_packets
        end
        @last_ack_eliciting_sent_at = nil
      end
    end

    private def effective_idle_timeout : Time::Span?
      local_timeout = @limits.max_idle_timeout
      peer_milliseconds = @peer_transport_parameters.try(&.max_idle_timeout_milliseconds) || 0_u64
      peer_timeout = peer_milliseconds.to_i64.milliseconds
      list_of_timeouts = [local_timeout, peer_timeout].select(&.positive?)
      list_of_timeouts.min?
    end

    private def next_probe_deadline : Time::Span?
      sent_at = @last_ack_eliciting_sent_at
      return nil unless sent_at
      return nil unless @list_of_spaces.any?(&.has_unacknowledged_packets?)
      # RFC 9002, section 6.2.2.1: no probe timer while the anti-amplification
      # limit blocks a full-size probe; it restarts when bytes arrive.
      return nil if amplification_blocked?
      sent_at + PROBE_TIMEOUT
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
        space_for(EncryptionLevel::Initial).discard
      end
      ack_eliciting = false
      FrameParser.each_frame(payload, header.packet_type) do |frame|
        ack_eliciting ||= frame.ack_eliciting?
        process_frame(frame, level)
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

    private def process_frame(frame : Frame, level : EncryptionLevel) : Nil
      return if @closed || @pending_close_frame
      space = space_for(level)
      if frame.is_a?(CryptoFrame)
        space.crypto_stream_reassembly.receive(frame.offset, frame.crypto_data) do |contiguous_bytes|
          @handshake_driver.receive_crypto_data(level, contiguous_bytes)
          collect_handshake_output
        end
      elsif frame.is_a?(AckFrame)
        space.process_ack_frame(frame)
      elsif frame.is_a?(ConnectionCloseFrame)
        @closed = true
        wipe_handshake_driver
        @list_of_events << ConnectionClosed.new(frame.error_code, String.new(frame.reason_phrase).scrub,
          closed_by_peer: true, application_error: frame.application_error?)
      elsif frame.is_a?(HandshakeDoneFrame) || frame.is_a?(NewTokenFrame)
        # RFC 9000, sections 19.7 and 19.20: only a server sends these.
        raise TransportError.new("a client sent frame type 0x#{frame.frame_type.to_s(16)}",
          TransportErrorCode::ProtocolViolation, frame.frame_type)
      elsif frame.is_a?(DatagramFrame)
        # RFC 9221, section 3.
        maximum = @limits.max_datagram_frame_size
        if maximum == 0 || frame.bytesize > maximum
          raise TransportError.new("a DATAGRAM frame was not negotiated or is too large",
            TransportErrorCode::ProtocolViolation, frame.frame_type)
        end
      end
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
      space_for(EncryptionLevel::Initial).discard
      space_for(EncryptionLevel::Handshake).discard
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
      Math.min(MINIMUM_INITIAL_DATAGRAM_BYTESIZE.to_u64, peer_maximum).to_i32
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
      list_of_frames : Array(Frame), carries_handshake_done : Bool

    private def build_datagram(now : Time::Span) : Bytes?
      budget = datagram_budget
      return nil if budget <= 0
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
        packet_number_bytesize = PacketNumber.bytesize_to_send(packet_number, space.largest_acknowledged_by_peer)
        overhead = packet_overhead_bytesize(level, packet_number_bytesize, write_protector)
        room = budget - used_bytesize - overhead
        next if room < 1
        plan = plan_packet(level, space, packet_number, packet_number_bytesize, room, now)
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
      datagram.to_slice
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

    # Chooses the frames of one packet within *room* bytes of payload.
    private def plan_packet(level : EncryptionLevel, space : PacketNumberSpace, packet_number : UInt64,
                            packet_number_bytesize : Int32, room : Int32, now : Time::Span) : PacketPlan?
      list_of_frames = [] of Frame
      remaining = room
      if close_frame = @pending_close_frame
        # Only a transport CONNECTION_CLOSE (0x1c) may go in every level.
        return nil if close_frame.bytesize > remaining
        list_of_frames << close_frame
        return PacketPlan.new(level, packet_number, packet_number_bytesize, list_of_frames, false)
      end
      if space.acknowledgment_pending?
        if ack_frame = space.take_ack_frame(now, ACK_DELAY_EXPONENT)
          if ack_frame.bytesize <= remaining
            list_of_frames << ack_frame
            remaining -= ack_frame.bytesize
          end
        end
      end
      carries_handshake_done = false
      if level.application? && @handshake_done_pending && remaining >= 1
        list_of_frames << HandshakeDoneFrame.new
        remaining -= 1
        @handshake_done_pending = false
        carries_handshake_done = true
      end
      while remaining > 0 && space.has_crypto_data_to_send?
        crypto_frame = space.take_crypto_frame(remaining)
        break unless crypto_frame
        list_of_frames << crypto_frame
        remaining -= crypto_frame.bytesize
      end
      return nil if list_of_frames.empty?
      PacketPlan.new(level, packet_number, packet_number_bytesize, list_of_frames, carries_handshake_done)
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
      record_packet_sent(space, plan, now)
    end

    private def record_packet_sent(space : PacketNumberSpace, plan : PacketPlan, now : Time::Span) : Nil
      ack_eliciting = plan.list_of_frames.any?(&.ack_eliciting?)
      list_of_crypto_ranges = [] of {UInt64, Int32}
      plan.list_of_frames.each do |frame|
        list_of_crypto_ranges << {frame.offset, frame.crypto_data.size} if frame.is_a?(CryptoFrame)
      end
      sent_packet = if ack_eliciting && (!list_of_crypto_ranges.empty? || plan.carries_handshake_done)
                      SentPacket.new(plan.packet_number, now, list_of_crypto_ranges, plan.carries_handshake_done)
                    end
      space.record_sent(plan.packet_number, sent_packet)
      if ack_eliciting
        @last_ack_eliciting_sent_at = now
        @last_activity_at = now
      end
    end
  end
end
