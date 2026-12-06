module Mica::QUIC
  # What this end has learned about ECN on the path (RFC 9000, section
  # 13.4.2).
  enum EcnValidationOutcome
    # This end sends every packet as not-ECT, so ECN is not in use and
    # there is no marking to validate; the peer's counts are recorded only.
    NotMarking
    # The peer reported a nonzero ECT(0) or ECT(1) count, a codepoint this
    # end never applied (section 13.4.2.1): validation fails, and ECN stays
    # off on this path (section 13.4.2.2).
    Failed
  end

  # What processing one ACK frame changed: the packets it newly
  # acknowledged and the packets it let loss detection declare lost.
  record AcknowledgmentResult, list_of_newly_acknowledged_packets : Array(SentPacket),
    list_of_lost_packets : Array(SentPacket)

  # What the loss detection timer did when it expired: declared packets of
  # *level* lost by the time threshold, or (when `probe_timeout?`) asked
  # for one or two probe packets in *level* (RFC 9002, Appendix A.9).
  record ExpiredLossDetectionTimer, level : EncryptionLevel, list_of_lost_packets : Array(SentPacket),
    probe_timeout : Bool do
    def probe_timeout? : Bool
      @probe_timeout
    end
  end

  # Loss detection for a server connection, sans-IO (RFC 9002, section 6
  # and Appendix A): the packets sent in each packet number space and not
  # yet acknowledged or lost, RTT samples from the ACK frames that
  # acknowledge them, loss by packet threshold and by time threshold, the
  # single loss detection timer with its probe timeout (PTO) and
  # exponential backoff, and persistent congestion (section 7.6). It feeds
  # every change in flight to a `CongestionController`.
  #
  # A server always assumes the client has validated its address
  # (PeerCompletedAddressValidation, Appendix A.8), so it arms no
  # anti-deadlock timer and resets the PTO backoff on every acknowledgment.
  #
  # Sent-packet records are bounded by `max_sent_packet_records` per space:
  # past it the oldest record of a packet that is neither ack-eliciting nor
  # in flight is forgotten, and `has_room_for_an_ack_eliciting_packet?`
  # turns false while no record can be. A packet in flight is always
  # recorded, so bytes in flight never lose track of it; only probes (which
  # the connection sends past the bound) and padded packets can take a
  # space past the bound, and they leave as they are acknowledged or lost.
  class LossDetection
    # kPacketThreshold (RFC 9002, section 6.1.1).
    PACKET_THRESHOLD = 3_u64
    # kPersistentCongestionThreshold (RFC 9002, section 7.6.1).
    PERSISTENT_CONGESTION_THRESHOLD = 3
    # max_ack_delay until the peer's transport parameters say otherwise
    # (RFC 9000, section 18.2).
    DEFAULT_MAX_ACK_DELAY = 25.milliseconds
    # The PTO backoff stops doubling past 2^16; the idle timeout ends the
    # connection long before.
    private MAXIMUM_BACKOFF_EXPONENT = 16

    getter round_trip_time_estimator : RoundTripTimeEstimator = RoundTripTimeEstimator.new
    getter congestion_controller : CongestionController
    getter max_sent_packet_records : Int32
    # pto_count: the PTO backoff exponent (RFC 9002, section 6.2.1).
    getter probe_timeout_count : Int32 = 0
    getter? handshake_confirmed : Bool = false
    # The peer's max_ack_delay transport parameter.
    property peer_max_ack_delay : Time::Span = DEFAULT_MAX_ACK_DELAY
    getter ecn_validation_outcome : EcnValidationOutcome = EcnValidationOutcome::NotMarking

    @list_of_sent_packets_by_level : Array(Array(SentPacket))
    @largest_acknowledged_by_level : Array(UInt64?)
    @loss_time_by_level : Array(Time::Span?)
    @last_ack_eliciting_sent_at_by_level : Array(Time::Span?)
    @latest_ecn_counts_by_level : Array(EcnCounts?)

    def initialize(@congestion_controller : CongestionController, *, @max_sent_packet_records : Int32)
      raise ArgumentError.new("max_sent_packet_records must be positive") if @max_sent_packet_records < 1
      level_count = EncryptionLevel.values.size
      @list_of_sent_packets_by_level = Array.new(level_count) { [] of SentPacket }
      @largest_acknowledged_by_level = Array(UInt64?).new(level_count, nil)
      @loss_time_by_level = Array(Time::Span?).new(level_count, nil)
      @last_ack_eliciting_sent_at_by_level = Array(Time::Span?).new(level_count, nil)
      @latest_ecn_counts_by_level = Array(EcnCounts?).new(level_count, nil)
    end

    # Returns the ECN counts of the last ACK frame in *level* that carried
    # them and raised the largest acknowledged packet number, nil before one.
    def ecn_counts(level : EncryptionLevel) : EcnCounts?
      @latest_ecn_counts_by_level[level.value]
    end

    # Returns the packets of *level* sent and not yet acknowledged, declared
    # lost or discarded, in packet number order.
    def list_of_unacknowledged_packets(level : EncryptionLevel) : Array(SentPacket)
      @list_of_sent_packets_by_level[level.value].dup
    end

    # Returns true while *level* has an ack-eliciting packet in flight.
    def has_ack_eliciting_packets_in_flight?(level : EncryptionLevel) : Bool
      @list_of_sent_packets_by_level[level.value].any?(&.ack_eliciting?)
    end

    # Returns true while another ack-eliciting packet of *level* would get
    # a record within `max_sent_packet_records`.
    def has_room_for_an_ack_eliciting_packet?(level : EncryptionLevel) : Bool
      list_of_sent_packets = @list_of_sent_packets_by_level[level.value]
      list_of_sent_packets.size < @max_sent_packet_records || list_of_sent_packets.any?(&.forgettable?)
    end

    # Records a packet sent in *level* (OnPacketSent, Appendix A.5).
    def record_packet_sent(level : EncryptionLevel, sent_packet : SentPacket) : Nil
      list_of_sent_packets = @list_of_sent_packets_by_level[level.value]
      if list_of_sent_packets.size >= @max_sent_packet_records
        forgettable_index = list_of_sent_packets.index(&.forgettable?)
        if forgettable_index
          list_of_sent_packets.delete_at(forgettable_index)
        elsif sent_packet.forgettable?
          # No record can be forgotten, and this packet (ACK frames only,
          # not in flight) needs none.
          return
        end
      end
      list_of_sent_packets << sent_packet
      return unless sent_packet.in_flight?
      @last_ack_eliciting_sent_at_by_level[level.value] = sent_packet.time_sent if sent_packet.ack_eliciting?
      @congestion_controller.on_packet_sent(sent_packet)
    end

    # Processes an ACK frame received in *level* (OnAckReceived, Appendix
    # A.7). *ack_delay* is the frame's ACK Delay decoded with the peer's
    # ack_delay_exponent; it is ignored for the Initial space (RFC 9002,
    # section 5.3). The caller has already checked that the frame
    # acknowledges only packet numbers that were sent.
    def process_acknowledgment(level : EncryptionLevel, ack_frame : AckFrame, ack_delay : Time::Span,
                               now : Time::Span) : AcknowledgmentResult
      largest_so_far = @largest_acknowledged_by_level[level.value]
      raises_largest_acknowledged = largest_so_far.nil? || ack_frame.largest_acknowledged > largest_so_far
      @largest_acknowledged_by_level[level.value] = ack_frame.largest_acknowledged if raises_largest_acknowledged
      list_of_newly_acknowledged_packets = take_newly_acknowledged_packets(level, ack_frame)
      if list_of_newly_acknowledged_packets.empty?
        return AcknowledgmentResult.new(list_of_newly_acknowledged_packets, [] of SentPacket)
      end
      largest_newly_acknowledged = list_of_newly_acknowledged_packets.max_by(&.packet_number)
      if largest_newly_acknowledged.packet_number == ack_frame.largest_acknowledged &&
         list_of_newly_acknowledged_packets.any?(&.ack_eliciting?)
        effective_ack_delay = level.initial? ? Time::Span.zero : ack_delay
        @round_trip_time_estimator.record_sample(now - largest_newly_acknowledged.time_sent,
          ack_delay: effective_ack_delay, now: now, is_handshake_confirmed: @handshake_confirmed,
          max_ack_delay: @peer_max_ack_delay)
      end
      if ecn_counts = ack_frame.ecn_counts
        record_ecn_counts(level, ecn_counts, raises_largest_acknowledged)
      end
      list_of_lost_packets = detect_and_remove_lost_packets(level, now)
      declare_lost(list_of_lost_packets, now) unless list_of_lost_packets.empty?
      @congestion_controller.on_packets_acknowledged(list_of_newly_acknowledged_packets, now)
      # A server's peer has always completed address validation.
      @probe_timeout_count = 0
      AcknowledgmentResult.new(list_of_newly_acknowledged_packets, list_of_lost_packets)
    end

    # Returns when the loss detection timer expires, nil when it is not
    # armed (SetLossDetectionTimer, Appendix A.8): the earliest time
    # threshold loss time if any, else the PTO, which is not armed while
    # the anti-amplification limit blocks sending (RFC 9002, section
    # 6.2.2.1) or when no ack-eliciting packet is in flight.
    def loss_detection_deadline(*, is_amplification_blocked : Bool) : Time::Span?
      if earliest_loss = earliest_loss_time_and_level
        return earliest_loss[0]
      end
      return nil if is_amplification_blocked
      probe_timeout = probe_timeout_and_level
      probe_timeout ? probe_timeout[0] : nil
    end

    # Runs the loss detection timer if it has expired at *now*
    # (OnLossDetectionTimeout, Appendix A.9): declares packets lost by the
    # time threshold, or counts a PTO (doubling the next one) and returns
    # the space to send probes in. Returns nil when the timer has not
    # expired.
    def handle_loss_detection_timeout(now : Time::Span, *, is_amplification_blocked : Bool) : ExpiredLossDetectionTimer?
      deadline = loss_detection_deadline(is_amplification_blocked: is_amplification_blocked)
      return nil unless deadline && deadline <= now
      if earliest_loss = earliest_loss_time_and_level
        level = earliest_loss[1]
        list_of_lost_packets = detect_and_remove_lost_packets(level, now)
        declare_lost(list_of_lost_packets, now) unless list_of_lost_packets.empty?
        return ExpiredLossDetectionTimer.new(level, list_of_lost_packets, false)
      end
      probe_timeout = probe_timeout_and_level
      return nil unless probe_timeout
      @probe_timeout_count += 1
      ExpiredLossDetectionTimer.new(probe_timeout[1], [] of SentPacket, true)
    end

    # Forgets the records of a space whose keys were discarded and takes
    # their bytes out of flight (RFC 9002, section 6.4, and Appendix A.11).
    def discard_packet_number_space(level : EncryptionLevel) : Nil
      list_of_sent_packets = @list_of_sent_packets_by_level[level.value]
      @congestion_controller.remove_discarded_packets(list_of_sent_packets)
      list_of_sent_packets.clear
      @last_ack_eliciting_sent_at_by_level[level.value] = nil
      @loss_time_by_level[level.value] = nil
      @probe_timeout_count = 0
    end

    # Records that the handshake is confirmed: the Application Data space
    # may arm the PTO and ack delays are capped by max_ack_delay. The PTO
    # backoff is left as it is (RFC 9002, Appendix A.7 and A.11 reset it on
    # an acknowledgment and on discarding keys; a server discards its
    # Handshake keys at confirmation, which resets it there).
    def confirm_handshake : Nil
      @handshake_confirmed = true
    end

    # Returns (smoothed_rtt + max(4 * rttvar, kGranularity) + max_ack_delay)
    # * kPersistentCongestionThreshold (RFC 9002, section 7.6.1).
    def persistent_congestion_duration : Time::Span
      (@round_trip_time_estimator.probe_timeout_base + @peer_max_ack_delay) * PERSISTENT_CONGESTION_THRESHOLD
    end

    # GetPtoTimeAndSpace (Appendix A.8): the earliest PTO across the spaces
    # with ack-eliciting packets in flight, the Application Data space only
    # once the handshake is confirmed and with max_ack_delay added.
    private def probe_timeout_and_level : {Time::Span, EncryptionLevel}?
      backoff_multiplier = 1_i64 << {@probe_timeout_count, MAXIMUM_BACKOFF_EXPONENT}.min
      duration = @round_trip_time_estimator.probe_timeout_base * backoff_multiplier
      earliest : {Time::Span, EncryptionLevel}? = nil
      EncryptionLevel.each do |level|
        next unless has_ack_eliciting_packets_in_flight?(level)
        last_sent_at = @last_ack_eliciting_sent_at_by_level[level.value]
        next unless last_sent_at
        space_duration = duration
        if level.application?
          break unless @handshake_confirmed
          space_duration += @peer_max_ack_delay * backoff_multiplier
        end
        candidate_time = last_sent_at + space_duration
        earliest = {candidate_time, level} if earliest.nil? || candidate_time < earliest[0]
      end
      earliest
    end

    # GetLossTimeAndSpace (Appendix A.8).
    private def earliest_loss_time_and_level : {Time::Span, EncryptionLevel}?
      earliest : {Time::Span, EncryptionLevel}? = nil
      EncryptionLevel.each do |level|
        loss_time = @loss_time_by_level[level.value]
        next unless loss_time
        earliest = {loss_time, level} if earliest.nil? || loss_time < earliest[0]
      end
      earliest
    end

    private def take_newly_acknowledged_packets(level : EncryptionLevel, ack_frame : AckFrame) : Array(SentPacket)
      list_of_acknowledged_ranges = [] of {UInt64, UInt64}
      ack_frame.each_acknowledged_range { |smallest, largest| list_of_acknowledged_ranges << {smallest, largest} }
      list_of_newly_acknowledged_packets = [] of SentPacket
      @list_of_sent_packets_by_level[level.value].reject! do |sent_packet|
        packet_number = sent_packet.packet_number
        is_acknowledged = list_of_acknowledged_ranges.any? { |(smallest, largest)| smallest <= packet_number <= largest }
        list_of_newly_acknowledged_packets << sent_packet if is_acknowledged
        is_acknowledged
      end
      list_of_newly_acknowledged_packets
    end

    # DetectAndRemoveLostPackets (Appendix A.10): a packet at or below the
    # largest acknowledged is lost once kPacketThreshold later packets were
    # acknowledged or it was sent a loss delay ago; the earliest pending
    # loss time arms the timer.
    private def detect_and_remove_lost_packets(level : EncryptionLevel, now : Time::Span) : Array(SentPacket)
      @loss_time_by_level[level.value] = nil
      largest_acknowledged = @largest_acknowledged_by_level[level.value]
      list_of_lost_packets = [] of SentPacket
      return list_of_lost_packets unless largest_acknowledged
      loss_delay = @round_trip_time_estimator.loss_delay
      lost_send_time = now - loss_delay
      @list_of_sent_packets_by_level[level.value].reject! do |sent_packet|
        next false if sent_packet.packet_number > largest_acknowledged
        if sent_packet.time_sent <= lost_send_time || largest_acknowledged >= sent_packet.packet_number + PACKET_THRESHOLD
          list_of_lost_packets << sent_packet
          next true
        end
        candidate_loss_time = sent_packet.time_sent + loss_delay
        current_loss_time = @loss_time_by_level[level.value]
        if current_loss_time.nil? || candidate_loss_time < current_loss_time
          @loss_time_by_level[level.value] = candidate_loss_time
        end
        false
      end
      list_of_lost_packets
    end

    private def declare_lost(list_of_lost_packets : Array(SentPacket), now : Time::Span) : Nil
      @congestion_controller.on_packets_lost(list_of_lost_packets, now)
      @congestion_controller.on_persistent_congestion if establishes_persistent_congestion?(list_of_lost_packets)
    end

    # Section 7.6.2, using the state of the one space that was acknowledged
    # (which the section allows): two ack-eliciting packets lost, both sent
    # after the first RTT sample, more than the persistent congestion
    # duration apart, with no packet between them acknowledged. Packets
    # between them are known unacknowledged when their packet numbers are
    # contiguous in the lost list; a gap (an acknowledged packet, or a
    # record forgotten under the bound) ends the run.
    private def establishes_persistent_congestion?(list_of_lost_packets : Array(SentPacket)) : Bool
      first_sample_taken_at = @round_trip_time_estimator.first_sample_taken_at
      return false unless first_sample_taken_at
      duration = persistent_congestion_duration
      earliest_in_run : SentPacket? = nil
      previous_packet_number : UInt64? = nil
      list_of_lost_packets.sort_by(&.packet_number).each do |lost_packet|
        if previous_packet_number && lost_packet.packet_number != previous_packet_number + 1
          earliest_in_run = nil
        end
        previous_packet_number = lost_packet.packet_number
        next unless lost_packet.ack_eliciting? && lost_packet.time_sent > first_sample_taken_at
        if run_start = earliest_in_run
          return true if lost_packet.time_sent - run_start.time_sent > duration
        else
          earliest_in_run = lost_packet
        end
      end
      false
    end

    # Records the peer's ECN counts (RFC 9000, section 13.4.2.1). This end
    # sends every packet not-ECT, so any ECT(0) or ECT(1) count is for a
    # codepoint it never applied and fails validation; an ACK frame that
    # does not raise the largest acknowledged never fails it.
    #
    # When ECN marking is added, this end counts the packets it sends with
    # each codepoint, validates each increase against the newly
    # acknowledged packets it marked, and treats an increase of the ECN-CE
    # count as a congestion event dated by the send time of the largest
    # acknowledged packet (RFC 9002, section 7.1 and Appendix B.7). Until
    # then, an ECN-CE count is recorded and not acted on.
    private def record_ecn_counts(level : EncryptionLevel, ecn_counts : EcnCounts, raises_largest_acknowledged : Bool) : Nil
      return unless raises_largest_acknowledged || @latest_ecn_counts_by_level[level.value].nil?
      @latest_ecn_counts_by_level[level.value] = ecn_counts
      return unless raises_largest_acknowledged
      if ecn_counts.ect0_count > 0 || ecn_counts.ect1_count > 0
        @ecn_validation_outcome = EcnValidationOutcome::Failed
      end
    end
  end
end
