require "./support"

private def sent_packet(packet_number : Int, time_sent : Time::Span, sent_bytes : Int32 = 1_200,
                        in_flight : Bool = true) : QUIC::SentPacket
  QUIC::SentPacket.new(packet_number.to_u64, time_sent, sent_bytes, ack_eliciting: in_flight, in_flight: in_flight)
end

describe Mica::QUIC::NewRenoCongestionController do
  it_satisfies "QUIC-9002-7.2-initial-window", "starts at min(10 * max_datagram_size, max(14720, 2 * max_datagram_size)) with a minimum of two datagrams" do
    QUIC::NewRenoCongestionController.new(1_200).congestion_window.should eq 12_000
    QUIC::NewRenoCongestionController.new(1_500).congestion_window.should eq 14_720
    QUIC::NewRenoCongestionController.new(9_000).congestion_window.should eq 18_000
    QUIC::NewRenoCongestionController.new(1_200).minimum_window.should eq 2_400
    QUIC::NewRenoCongestionController.new(1_200).bytes_acknowledged_toward_window_growth.should eq 0
    expect_raises(ArgumentError) { QUIC::NewRenoCongestionController.new(1_000) }
  end

  it_satisfies "QUIC-9002-7.3.1-slow-start", "grows the window by the bytes acknowledged in slow start and counts only in-flight packets" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 0.seconds))
    controller.on_packet_sent(sent_packet(1, 0.seconds, sent_bytes: 50, in_flight: false))
    controller.bytes_in_flight.should eq 1_200
    controller.bytes_available.should eq 10_800
    controller.can_send?(10_800).should be_true
    controller.can_send?(10_801).should be_false
    controller.on_packets_acknowledged([sent_packet(0, 0.seconds), sent_packet(1, 0.seconds, sent_bytes: 50, in_flight: false)], 10.milliseconds)
    controller.bytes_in_flight.should eq 0
    controller.congestion_window.should eq 13_200
    controller.in_slow_start?.should be_true
    # A probe can take bytes in flight past the window; none are left then.
    12.times { |packet_number| controller.on_packet_sent(sent_packet(packet_number + 2, 20.milliseconds)) }
    controller.bytes_in_flight.should eq 14_400
    controller.bytes_available.should eq 0
  end

  it_satisfies({"QUIC-9002-7.3.2-recovery", "QUIC-9002-7.3.3-congestion-avoidance"}, "halves the window once per recovery period keyed on send time, then grows by one datagram per window") do
    controller = QUIC::NewRenoCongestionController.new
    4.times { |packet_number| controller.on_packet_sent(sent_packet(packet_number, 1.second)) }
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    controller.slow_start_threshold.should eq 6_000
    controller.congestion_window.should eq 6_000
    controller.congestion_recovery_started_at.should eq 2.seconds
    # Entering recovery lets one packet past the window (Appendix B.6).
    controller.has_a_recovery_packet_allowance?.should be_true
    controller.end_recovery_packet_allowance
    controller.has_a_recovery_packet_allowance?.should be_false
    # A loss of a packet sent before the recovery period began is part of
    # the same event.
    controller.on_packets_lost([sent_packet(1, 1.second)], 2_500.milliseconds)
    controller.congestion_window.should eq 6_000
    # Acknowledgments of packets sent before it do not grow the window.
    controller.on_packets_acknowledged([sent_packet(2, 1.second)], 3.seconds)
    controller.congestion_window.should eq 6_000
    # After recovery: congestion avoidance, one 1,200-byte datagram once a
    # full 6,000-byte window has been acknowledged, not before.
    list_of_packets_after_recovery = (4..8).map { |packet_number| sent_packet(packet_number, 3.seconds) }
    list_of_packets_after_recovery.each { |packet| controller.on_packet_sent(packet) }
    controller.on_packets_acknowledged(list_of_packets_after_recovery[0, 4], 3_100.milliseconds)
    controller.in_slow_start?.should be_false
    controller.congestion_window.should eq 6_000
    controller.on_packets_acknowledged(list_of_packets_after_recovery[4, 1], 3_100.milliseconds)
    controller.congestion_window.should eq 7_200
    # A loss after recovery is a new event, floored at the minimum window.
    small = QUIC::NewRenoCongestionController.new
    small.on_persistent_congestion
    small.on_packets_lost([sent_packet(9, 5.seconds)], 6.seconds)
    small.congestion_window.should eq 2_400
  end

  it_satisfies "QUIC-9002-7.3.2-recovery", "keys a congestion event on the latest lost send time, so a pass losing packets from before and after recovery began starts a new period" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 1.second))
    controller.on_packet_sent(sent_packet(1, 1.second))
    controller.on_packet_sent(sent_packet(2, 3.seconds))
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    controller.congestion_window.should eq 6_000
    controller.end_recovery_packet_allowance
    # Packet 1 was sent before the recovery period began at 2 s, packet 2
    # after: the pass is a new congestion event (Appendix B.8).
    controller.on_packets_lost([sent_packet(1, 1.second), sent_packet(2, 3.seconds)], 4.seconds)
    controller.slow_start_threshold.should eq 3_000
    controller.congestion_window.should eq 3_000
    controller.congestion_recovery_started_at.should eq 4.seconds
    controller.has_a_recovery_packet_allowance?.should be_true
  end

  it_satisfies "QUIC-9002-7.3.3-congestion-avoidance", "drops the bytes counted toward window growth at a congestion event" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 1.second))
    controller.on_packet_sent(sent_packet(1, 3.seconds))
    controller.on_packet_sent(sent_packet(2, 4.seconds))
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    # Packet 1, sent after recovery began, is acknowledged in congestion
    # avoidance: its bytes count toward the next 1,200 bytes of growth.
    controller.on_packets_acknowledged([sent_packet(1, 3.seconds)], 3_500.milliseconds)
    controller.bytes_acknowledged_toward_window_growth.should eq 1_200
    # A new congestion event counts again from zero (section 7.3.3).
    controller.on_packets_lost([sent_packet(2, 4.seconds)], 5.seconds)
    controller.congestion_window.should eq 3_000
    controller.bytes_acknowledged_toward_window_growth.should eq 0
    # So does persistent congestion: slow start back from the minimum
    # window must not reach congestion avoidance with bytes already counted.
    controller.on_packet_sent(sent_packet(3, 6.seconds))
    controller.on_packets_acknowledged([sent_packet(3, 6.seconds)], 6_500.milliseconds)
    controller.bytes_acknowledged_toward_window_growth.should eq 1_200
    controller.on_persistent_congestion
    controller.bytes_acknowledged_toward_window_growth.should eq 0
  end

  it_satisfies "QUIC-9002-7.3.3-byte-counting", "grows by exactly one max_datagram_size per window of small packets acknowledged in congestion avoidance" do
    controller = QUIC::NewRenoCongestionController.new
    # Slow start to 240,000 bytes, then a loss halves it to 120,000.
    controller.on_packets_acknowledged([sent_packet(0, 0.seconds, sent_bytes: 228_000)], 10.milliseconds)
    controller.congestion_window.should eq 240_000
    controller.on_packets_lost([sent_packet(1, 0.seconds)], 20.milliseconds)
    controller.congestion_window.should eq 120_000
    # 2,400 packets of 50 bytes sent after recovery began: one full window.
    list_of_small_packets = (2...2_402).map { |packet_number| sent_packet(packet_number, 30.milliseconds, sent_bytes: 50) }
    list_of_small_packets.each { |packet| controller.on_packet_sent(packet) }
    list_of_small_packets[0, 2_399].each { |packet| controller.on_packets_acknowledged([packet], 40.milliseconds) }
    controller.congestion_window.should eq 120_000
    controller.on_packets_acknowledged([list_of_small_packets.last], 40.milliseconds)
    controller.congestion_window.should eq 121_200
    controller.bytes_acknowledged_toward_window_growth.should eq 0
  end

  it_satisfies "QUIC-9002-7.3.3-byte-counting", "carries the bytes acknowledged past a full window toward the next one" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packets_lost([sent_packet(0, 0.seconds)], 10.milliseconds)
    controller.congestion_window.should eq 6_000
    # Six 1,100-byte packets: 6,600 bytes, one window of 6,000 and 600 over.
    list_of_packets = (1..12).map { |packet_number| sent_packet(packet_number, 20.milliseconds, sent_bytes: 1_100) }
    list_of_packets.each { |packet| controller.on_packet_sent(packet) }
    controller.on_packets_acknowledged(list_of_packets[0, 6], 30.milliseconds)
    controller.congestion_window.should eq 7_200
    controller.bytes_acknowledged_toward_window_growth.should eq 600
    # Six more: 600 + 6,600 = 7,200 bytes, exactly the new window.
    controller.on_packets_acknowledged(list_of_packets[6, 6], 40.milliseconds)
    controller.congestion_window.should eq 8_400
    controller.bytes_acknowledged_toward_window_growth.should eq 0
  end

  it_satisfies "QUIC-9002-7.3.2-recovery", "ignores a lost packet that was not in flight: no bytes leave flight and no congestion event starts" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 0.seconds))
    controller.on_packets_lost([sent_packet(1, 10.milliseconds, in_flight: false)], 1.second)
    controller.bytes_in_flight.should eq 1_200
    controller.congestion_window.should eq 12_000
    controller.congestion_recovery_started_at.should be_nil
    controller.has_a_recovery_packet_allowance?.should be_false
  end

  it_satisfies "QUIC-9002-7.3.2-recovery-allowance", "allows one packet only from entering recovery until it is spent, the recovery period ends, or persistent congestion" do
    controller = QUIC::NewRenoCongestionController.new
    controller.has_a_recovery_packet_allowance?.should be_false
    4.times { |packet_number| controller.on_packet_sent(sent_packet(packet_number, 1.second)) }
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    controller.has_a_recovery_packet_allowance?.should be_true
    # A packet sent before recovery began is acknowledged: still recovering.
    controller.on_packets_acknowledged([sent_packet(1, 1.second)], 2_100.milliseconds)
    controller.has_a_recovery_packet_allowance?.should be_true
    # A packet sent after recovery began is acknowledged: recovery is over.
    controller.on_packet_sent(sent_packet(4, 2_200.milliseconds))
    controller.on_packets_acknowledged([sent_packet(4, 2_200.milliseconds)], 2_300.milliseconds)
    controller.has_a_recovery_packet_allowance?.should be_false
    # A later loss in the same recovery period gives no new allowance.
    controller.on_packets_lost([sent_packet(2, 1.second)], 2_400.milliseconds)
    controller.has_a_recovery_packet_allowance?.should be_false
    # A new congestion event gives one; persistent congestion ends it.
    controller.on_packet_sent(sent_packet(5, 2_500.milliseconds))
    controller.on_packets_lost([sent_packet(5, 2_500.milliseconds)], 3.seconds)
    controller.has_a_recovery_packet_allowance?.should be_true
    controller.on_persistent_congestion
    controller.has_a_recovery_packet_allowance?.should be_false
  end

  it_satisfies "QUIC-9002-7.3.2-recovery-allowance", "ends the recovery allowance when the recovery period ends while the sender is application limited" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 1.second))
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    controller.has_a_recovery_packet_allowance?.should be_true
    controller.application_limited = true
    controller.on_packet_sent(sent_packet(1, 2_200.milliseconds))
    controller.on_packets_acknowledged([sent_packet(1, 2_200.milliseconds)], 2_300.milliseconds)
    controller.has_a_recovery_packet_allowance?.should be_false
    # Application limited: the window stays at the halved 6,000.
    controller.congestion_window.should eq 6_000
  end

  it_satisfies "QUIC-9002-7.8-application-limited", "does not grow the window while the sender is application limited" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 0.seconds))
    controller.application_limited = true
    controller.on_packets_acknowledged([sent_packet(0, 0.seconds)], 10.milliseconds)
    controller.bytes_in_flight.should eq 0
    controller.congestion_window.should eq 12_000
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "collapses the window to the minimum and ends the recovery period on persistent congestion" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packets_lost([sent_packet(0, 1.second)], 2.seconds)
    controller.on_persistent_congestion
    controller.congestion_window.should eq 2_400
    controller.congestion_recovery_started_at.should be_nil
  end

  it_satisfies "QUIC-9002-6.4-discard-space", "removes discarded packets from bytes in flight without a congestion event" do
    controller = QUIC::NewRenoCongestionController.new
    controller.on_packet_sent(sent_packet(0, 0.seconds))
    controller.on_packet_sent(sent_packet(1, 0.seconds))
    # Packet 2 carried only ACK frames: it was never in flight, so
    # discarding it leaves the bytes of packet 1 in flight (Appendix B.9).
    controller.remove_discarded_packets([sent_packet(0, 0.seconds), sent_packet(2, 0.seconds, sent_bytes: 50, in_flight: false)])
    controller.bytes_in_flight.should eq 1_200
    controller.congestion_window.should eq 12_000
    controller.congestion_recovery_started_at.should be_nil
  end
end

describe Mica::QUIC::SentPacket do
  it_satisfies "QUIC-9002-2-in-flight", "counts a packet in flight when it is ack-eliciting or carries any PADDING frame" do
    QUIC::SentPacket.counts_toward_bytes_in_flight?(has_ack_eliciting_frames: true, has_padding_frames: false).should be_true
    QUIC::SentPacket.counts_toward_bytes_in_flight?(has_ack_eliciting_frames: false, has_padding_frames: true).should be_true
    QUIC::SentPacket.counts_toward_bytes_in_flight?(has_ack_eliciting_frames: false, has_padding_frames: false).should be_false
  end
end

describe Mica::QUIC::Pacer do
  it_satisfies "QUIC-9002-7.7-pacing", "lets a burst of ten packets go, then spaces packets at 1.25 * cwnd / smoothed_rtt" do
    controller = QUIC::NewRenoCongestionController.new
    # 1.25 * 12,000 bytes / 100 ms = 150,000 bytes per second.
    rate = controller.pacing_rate_in_bytes_per_second(100.milliseconds)
    rate.should eq 150_000.0
    pacer = QUIC::Pacer.new(max_datagram_size: 1_200)
    pacer.burst_bytesize.should eq 12_000
    # A bucket never refilled holds one full burst.
    pacer.time_when_bucket_holds(12_000).should be_nil
    10.times do
      pacer.refill_bucket_until(0.seconds, rate)
      pacer.time_when_bucket_holds(1_200).should be_nil
      pacer.record_packet_sent(1_200, 0.seconds, rate)
    end
    # 1,200 bytes at 150,000 bytes per second: 8 ms.
    pacer.refill_bucket_until(0.seconds, rate)
    pacer.time_when_bucket_holds(1_200).should eq 8.milliseconds
    # Asking changes nothing; refilling at 8 ms lets the packet go.
    pacer.time_when_bucket_holds(1_200).should eq 8.milliseconds
    pacer.available_bytes.should eq 0.0
    pacer.refill_bucket_until(8.milliseconds, rate)
    pacer.time_when_bucket_holds(1_200).should be_nil
    pacer.available_bytes.should eq 1_200.0
    # After a long idle period the bucket holds one burst, no more.
    pacer.refill_bucket_until(10.seconds, rate)
    pacer.available_bytes.should eq 12_000.0
  end

  it_satisfies "QUIC-9002-7.7-pacing", "fills at the old rate until a refill sets a new one, and never forward from a refill dated later" do
    pacer = QUIC::Pacer.new(max_datagram_size: 1_200)
    pacer.record_packet_sent(12_000, 0.seconds, 150_000.0)
    # 4 ms at 150,000 bytes per second add 600 bytes; the new rate of
    # 300,000 applies only from 4 ms on.
    pacer.refill_bucket_until(4.milliseconds, 300_000.0)
    pacer.available_bytes.should eq 600.0
    pacer.time_when_bucket_holds(1_200).should eq 6.milliseconds
    # A refill dated before the last one adds nothing, and the clock stays
    # at 4 ms: a refill at 5 ms then adds 1 ms at 300,000 bytes per second,
    # 300 bytes, not the 2 ms a clock moved back to 3 ms would credit.
    pacer.refill_bucket_until(3.milliseconds, 300_000.0)
    pacer.available_bytes.should eq 600.0
    pacer.refill_bucket_until(5.milliseconds, 300_000.0)
    pacer.available_bytes.should eq 900.0
  end

  it_satisfies "QUIC-9002-7.7-pacing", "refuses a rate that is not positive and a packet larger than one burst" do
    pacer = QUIC::Pacer.new(max_datagram_size: 1_200)
    expect_raises(ArgumentError, /bytes_per_second/) { pacer.refill_bucket_until(0.seconds, 0.0) }
    expect_raises(ArgumentError, /one burst/) { pacer.time_when_bucket_holds(12_001) }
    expect_raises(ArgumentError, /burst_packet_count/) { QUIC::Pacer.new(burst_packet_count: 0) }
    QUIC::Pacer.new(burst_packet_count: 1).burst_bytesize.should eq 1_200
    # The first refill, however late, finds the bucket full and no fuller.
    late_pacer = QUIC::Pacer.new(max_datagram_size: 1_200)
    late_pacer.refill_bucket_until(3_600.seconds, 150_000.0)
    late_pacer.available_bytes.should eq 12_000.0
    # Any positive rate is accepted, and a wait converts to whole nanoseconds:
    # 1,200 bytes at 1,200 bytes per second is exactly one second.
    slow_pacer = QUIC::Pacer.new(max_datagram_size: 1_200)
    slow_pacer.record_packet_sent(12_000, 0.seconds, 0.5)
    slow_pacer.refill_bucket_until(0.seconds, 1_200.0)
    slow_pacer.time_when_bucket_holds(1_200).should eq 1.second
  end

  it_satisfies "QUIC-9002-7.7-pacer-burst", "limits a burst to the initial congestion window" do
    # Ten 1,500-byte packets would be 15,000 bytes; the initial window for
    # 1,500-byte datagrams is 14,720.
    QUIC::Pacer.new(max_datagram_size: 1_500).burst_bytesize.should eq 14_720
    QUIC::Pacer.new(max_datagram_size: 1_200, burst_packet_count: 20).burst_bytesize.should eq 12_000
  end
end
