module Mica::QUIC
  # The NewReno congestion controller of RFC 9002, section 7 and Appendix
  # B: slow start from an initial window, a recovery period on loss keyed
  # on the time the lost packet was sent, congestion avoidance above the
  # slow start threshold, and a collapse to the minimum window on
  # persistent congestion.
  #
  # ```
  # controller = Mica::QUIC::NewRenoCongestionController.new(max_datagram_size: 1_200)
  # controller.congestion_window # => 12_000
  # ```
  class NewRenoCongestionController < CongestionController
    # kLossReductionFactor (RFC 9002, section 7.3.2), as a fraction.
    LOSS_REDUCTION_NUMERATOR   = 1
    LOSS_REDUCTION_DENOMINATOR = 2

    getter congestion_window : Int64
    getter bytes_in_flight : Int64 = 0_i64
    # ssthresh: the window below which the controller is in slow start;
    # Int64::MAX until the first congestion event.
    getter slow_start_threshold : Int64 = Int64::MAX
    # congestion_recovery_start_time: when the current recovery period
    # began, nil outside one (Appendix B.2).
    getter congestion_recovery_started_at : Time::Span?
    # Bytes acknowledged in congestion avoidance since the window last grew:
    # each full window of them adds one max_datagram_size (section 7.3.3).
    getter bytes_acknowledged_toward_window_growth : Int64 = 0_i64

    def initialize(max_datagram_size : Int32 = MINIMUM_INITIAL_DATAGRAM_BYTESIZE)
      super(max_datagram_size)
      @congestion_window = initial_window
    end

    # kInitialWindow: min(10 * max_datagram_size, max(14720, 2 *
    # max_datagram_size)) (RFC 9002, section 7.2).
    def initial_window : Int64
      {10_i64 * max_datagram_size, {14_720_i64, 2_i64 * max_datagram_size}.max}.min
    end

    # kMinimumWindow: 2 * max_datagram_size (RFC 9002, section 7.2).
    def minimum_window : Int64
      2_i64 * max_datagram_size
    end

    # Returns true while the window is below the slow start threshold.
    def in_slow_start? : Bool
      @congestion_window < @slow_start_threshold
    end

    def on_packet_sent(sent_packet : SentPacket) : Nil
      @bytes_in_flight += sent_packet.sent_bytes if sent_packet.in_flight?
    end

    def on_packets_acknowledged(list_of_acknowledged_packets : Array(SentPacket), now : Time::Span) : Nil
      list_of_acknowledged_packets.each do |acknowledged_packet|
        next unless acknowledged_packet.in_flight?
        remove_from_bytes_in_flight(acknowledged_packet.sent_bytes)
        # Section 7.8: no growth while the window is underused.
        next if application_limited?
        # Section 7.3.2: no growth during a recovery period.
        next if in_congestion_recovery?(acknowledged_packet.time_sent)
        # A packet sent after recovery began is acknowledged: the recovery
        # period has ended, and so has the packet entering it allowed.
        end_recovery_packet_allowance
        if in_slow_start?
          @congestion_window += acknowledged_packet.sent_bytes
        else
          grow_in_congestion_avoidance(acknowledged_packet.sent_bytes)
        end
      end
    end

    def on_packets_lost(list_of_lost_packets : Array(SentPacket), now : Time::Span) : Nil
      sent_time_of_last_loss = nil
      list_of_lost_packets.each do |lost_packet|
        next unless lost_packet.in_flight?
        remove_from_bytes_in_flight(lost_packet.sent_bytes)
        if sent_time_of_last_loss.nil? || lost_packet.time_sent > sent_time_of_last_loss
          sent_time_of_last_loss = lost_packet.time_sent
        end
      end
      start_congestion_event(sent_time_of_last_loss, now) if sent_time_of_last_loss
    end

    def on_persistent_congestion : Nil
      @congestion_window = minimum_window
      @congestion_recovery_started_at = nil
      @bytes_acknowledged_toward_window_growth = 0_i64
      end_recovery_packet_allowance
    end

    def remove_discarded_packets(list_of_discarded_packets : Array(SentPacket)) : Nil
      list_of_discarded_packets.each do |discarded_packet|
        remove_from_bytes_in_flight(discarded_packet.sent_bytes) if discarded_packet.in_flight?
      end
    end

    # Returns true when a packet sent at *time_sent* was sent before or at
    # the start of the current recovery period (InCongestionRecovery,
    # Appendix B.5).
    def in_congestion_recovery?(time_sent : Time::Span) : Bool
      recovery_started_at = @congestion_recovery_started_at
      return false unless recovery_started_at
      time_sent <= recovery_started_at
    end

    # OnCongestionEvent (Appendix B.6): one reduction per recovery period.
    private def start_congestion_event(time_sent : Time::Span, now : Time::Span) : Nil
      return if in_congestion_recovery?(time_sent)
      @congestion_recovery_started_at = now
      @slow_start_threshold = @congestion_window * LOSS_REDUCTION_NUMERATOR // LOSS_REDUCTION_DENOMINATOR
      @congestion_window = {@slow_start_threshold, minimum_window}.max
      @bytes_acknowledged_toward_window_growth = 0_i64
      @has_a_recovery_packet_allowance = true
    end

    # Congestion avoidance by byte counting (section 7.3.3, which limits
    # growth to one max_datagram_size per congestion window acknowledged):
    # acknowledged bytes accumulate, and each time they reach the window
    # it grows by exactly one max_datagram_size. Small packets add up to
    # the same growth per window as full-size ones.
    private def grow_in_congestion_avoidance(acknowledged_bytes : Int32) : Nil
      @bytes_acknowledged_toward_window_growth += acknowledged_bytes
      return if @bytes_acknowledged_toward_window_growth < @congestion_window
      @bytes_acknowledged_toward_window_growth -= @congestion_window
      @congestion_window += max_datagram_size
    end

    private def remove_from_bytes_in_flight(sent_bytes : Int32) : Nil
      @bytes_in_flight = {@bytes_in_flight - sent_bytes, 0_i64}.max
    end
  end
end
