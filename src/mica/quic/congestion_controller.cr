module Mica::QUIC
  # Decides how many bytes a connection may have in flight (RFC 9002,
  # section 7). `LossDetection` feeds it every packet sent, acknowledged,
  # lost or discarded; `ServerConnection` asks it before sending an
  # ack-eliciting packet and reads its pacing rate. `NewRenoCongestionController`
  # is the first implementation; a delay-based one subclasses this too.
  #
  # Packets that carry only ACK frames (or CONNECTION_CLOSE) are never held
  # back by it, and probe packets sent on a PTO may exceed its window
  # (section 7.5).
  abstract class CongestionController
    # The largest datagram this end sends, which the window is counted in
    # (max_datagram_size, RFC 9002 Appendix B.2).
    getter max_datagram_size : Int32

    # True while the sender is application limited: it stopped sending for
    # lack of data, not for lack of window or pacing. The window does not
    # grow on acknowledgments while it is (RFC 9002, section 7.8). The
    # connection sets it after each round of sending.
    property? application_limited : Bool = false

    # True only at the moment recovery is entered: a congestion event lets
    # a single ack-eliciting packet past a full window to speed up loss
    # recovery (RFC 9002, sections 7 and 7.3.2, and MaybeSendOnePacket in
    # Appendix B.6). It never lets a packet past the pacer. It ends at the
    # first of these:
    #
    # - the connection sends that packet;
    # - the connection's first send opportunity after the congestion event
    #   ends, whether or not the packet went;
    # - an in-flight packet sent after the recovery period began is
    #   acknowledged, which ends the period, application limited or not;
    # - persistent congestion is established.
    getter? has_a_recovery_packet_allowance : Bool = false

    # kInitialWindow for *max_datagram_size*: min(10 * max_datagram_size,
    # max(14720, 2 * max_datagram_size)) (RFC 9002, section 7.2). The pacer
    # limits its bursts to it too (section 7.7).
    def self.initial_window_for(max_datagram_size : Int32) : Int64
      {10_i64 * max_datagram_size, {14_720_i64, 2_i64 * max_datagram_size}.max}.min
    end

    def initialize(@max_datagram_size : Int32 = MINIMUM_INITIAL_DATAGRAM_BYTESIZE)
      raise ArgumentError.new("max_datagram_size must be at least 1200") if @max_datagram_size < MINIMUM_INITIAL_DATAGRAM_BYTESIZE
    end

    # Returns the congestion window in bytes.
    abstract def congestion_window : Int64

    # Returns the bytes of in-flight packets not yet acknowledged, declared
    # lost or discarded.
    abstract def bytes_in_flight : Int64

    # Records an in-flight packet that was sent (OnPacketSentCC, Appendix
    # B.4).
    abstract def on_packet_sent(sent_packet : SentPacket) : Nil

    # Records packets newly acknowledged by one ACK frame (OnPacketsAcked,
    # Appendix B.5).
    abstract def on_packets_acknowledged(list_of_acknowledged_packets : Array(SentPacket), now : Time::Span) : Nil

    # Records packets declared lost by one detection pass (OnPacketsLost,
    # Appendix B.8), a congestion event when any was in flight.
    abstract def on_packets_lost(list_of_lost_packets : Array(SentPacket), now : Time::Span) : Nil

    # Collapses the window after `LossDetection` establishes persistent
    # congestion (RFC 9002, section 7.6.2).
    abstract def on_persistent_congestion : Nil

    # Takes packets of a discarded packet number space out of bytes in
    # flight without treating them as acknowledged or lost (Appendix B.9).
    abstract def remove_discarded_packets(list_of_discarded_packets : Array(SentPacket)) : Nil

    # Ends the single packet entering recovery allows past the window,
    # because it was sent or because the moment of entering recovery passed.
    def end_recovery_packet_allowance : Nil
      @has_a_recovery_packet_allowance = false
    end

    # Grants the single packet entering recovery allows past the window. A
    # subclass calls it at its congestion event.
    protected def begin_recovery_packet_allowance : Nil
      @has_a_recovery_packet_allowance = true
    end

    # Returns the window left: the congestion window less bytes in flight,
    # never negative.
    def bytes_available : Int64
      {congestion_window - bytes_in_flight, 0_i64}.max
    end

    # Returns true when an in-flight packet of *packet_bytesize* fits in the
    # window (RFC 9002, section 7: bytes in flight never exceed it, except
    # for probes).
    def can_send?(packet_bytesize : Int32) : Bool
      bytes_in_flight + packet_bytesize <= congestion_window
    end

    # The pacing hook (RFC 9002, section 7.7): the rate, in bytes per
    # second, `Pacer` spreads in-flight packets at, N * congestion_window /
    # smoothed_rtt with N = 1.25.
    def pacing_rate_in_bytes_per_second(smoothed_round_trip_time : Time::Span) : Float64
      round_trip_seconds = {smoothed_round_trip_time, RoundTripTimeEstimator::TIMER_GRANULARITY}.max.total_seconds
      Pacer::RATE_MULTIPLIER * congestion_window / round_trip_seconds
    end
  end
end
