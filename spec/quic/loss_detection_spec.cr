require "./support"

private alias Level = QUIC::EncryptionLevel

private def sent_packet(packet_number : Int, time_sent : Time::Span, ack_eliciting : Bool = true) : QUIC::SentPacket
  QUIC::SentPacket.new(packet_number.to_u64, time_sent, 1_200, ack_eliciting: ack_eliciting, in_flight: ack_eliciting)
end

# An ACK frame for ranges given as {smallest, largest}, largest first.
private def ack_of(*list_of_ranges : {Int32, Int32}, ecn_counts : QUIC::EcnCounts? = nil) : QUIC::AckFrame
  ranges = list_of_ranges.to_a.map { |(smallest, largest)| {smallest.to_u64, largest.to_u64} }
  frame = QUIC::AckFrame.from_list_of_packet_number_ranges(ranges, 0_u64)
  QUIC::AckFrame.new(frame.largest_acknowledged, 0_u64, frame.first_ack_range, frame.list_of_ack_ranges, ecn_counts)
end

private def new_loss_detection(max_sent_packet_records : Int32 = 100,
                               controller : QUIC::NewRenoCongestionController = QUIC::NewRenoCongestionController.new) : QUIC::LossDetection
  QUIC::LossDetection.new(controller, max_sent_packet_records: max_sent_packet_records)
end

private def seconds(value : Float64) : Time::Span
  Time::Span.new(nanoseconds: (value * 1_000_000_000).round.to_i64)
end

describe Mica::QUIC::LossDetection do
  it_satisfies "QUIC-9002-6.1.1-packet-threshold", "declares a packet lost once a packet three numbers later is acknowledged" do
    detection = new_loss_detection
    5.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    detection.congestion_controller.bytes_in_flight.should eq 6_000
    result = detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}), 0.seconds, 10.milliseconds)
    result.list_of_newly_acknowledged_packets.map(&.packet_number).should eq [3_u64]
    result.list_of_lost_packets.map(&.packet_number).should eq [0_u64]
    detection.congestion_controller.bytes_in_flight.should eq 3_600
    detection.list_of_unacknowledged_packets(Level::Handshake).map(&.packet_number).should eq [1_u64, 2_u64, 4_u64]
  end

  it_satisfies "QUIC-9002-6.1.2-time-threshold", "arms the loss timer for packets below the threshold and declares them lost when it fires" do
    detection = new_loss_detection
    5.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}), 0.seconds, 10.milliseconds)
    # RTT 10 ms: packets 1 and 2 are lost 9/8 * 10 ms after they were sent.
    deadline = detection.loss_detection_deadline(is_amplification_blocked: false)
    deadline.should eq 11_250.microseconds
    # The time threshold timer runs even while the amplification limit holds.
    detection.loss_detection_deadline(is_amplification_blocked: true).should eq 11_250.microseconds
    detection.handle_loss_detection_timeout(11.milliseconds, is_amplification_blocked: false).should be_nil
    expired = detection.handle_loss_detection_timeout(11_250.microseconds, is_amplification_blocked: false)
    expired = expired.should_not be_nil
    expired.probe_timeout?.should be_false
    expired.level.should eq Level::Handshake
    expired.list_of_lost_packets.map(&.packet_number).should eq [1_u64, 2_u64]
    # Packet 4 is above the largest acknowledged: only the PTO covers it.
    detection.list_of_unacknowledged_packets(Level::Handshake).map(&.packet_number).should eq [4_u64]
    # PTO from the 10 ms sample: 10 ms + 4 * 5 ms after packet 4 was sent.
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 30.milliseconds
  end

  it_satisfies({"QUIC-9002-6.2.1-pto-backoff", "QUIC-9002-6.2.1-pto-spaces"}, "arms the PTO on the earliest space, doubles it on each expiry and resets it on an acknowledgment") do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Initial, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 100.milliseconds))
    # Nothing in flight in Application Data is not armed before confirmation.
    detection.record_packet_sent(Level::Application, sent_packet(0, 50.milliseconds))
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 999.milliseconds
    # RFC 9002, section 6.2.2.1: no PTO while the amplification limit blocks.
    detection.loss_detection_deadline(is_amplification_blocked: true).should be_nil
    expired = detection.handle_loss_detection_timeout(999.milliseconds, is_amplification_blocked: false).should_not be_nil
    expired.probe_timeout?.should be_true
    expired.level.should eq Level::Initial
    detection.probe_timeout_count.should eq 1
    # Doubled: 0 + 1,998 ms for Initial, 100 + 1,998 ms for Handshake.
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 1_998.milliseconds
    detection.handle_loss_detection_timeout(1_998.milliseconds, is_amplification_blocked: false)
    detection.probe_timeout_count.should eq 2
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 999.milliseconds * 4
    detection.process_acknowledgment(Level::Initial, ack_of({0, 0}), 0.seconds, 4.seconds)
    detection.probe_timeout_count.should eq 0
  end

  it_satisfies "QUIC-9002-6.2.1-pto-duration", "adds max_ack_delay only for Application Data, which is armed only once the handshake is confirmed" do
    detection = new_loss_detection
    detection.peer_max_ack_delay = 40.milliseconds
    detection.record_packet_sent(Level::Application, sent_packet(0, 10.milliseconds))
    detection.loss_detection_deadline(is_amplification_blocked: false).should be_nil
    detection.confirm_handshake
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 10.milliseconds + 999.milliseconds + 40.milliseconds
    detection.handle_loss_detection_timeout(2.seconds, is_amplification_blocked: false)
    detection.probe_timeout_count.should eq 1
    # Backoff doubles max_ack_delay as well.
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 10.milliseconds + (999.milliseconds + 40.milliseconds) * 2
    # Confirming the handshake resets the backoff.
    detection.confirm_handshake
    detection.probe_timeout_count.should eq 0
  end

  it_satisfies "QUIC-9002-5.3-ack-delay", "ignores the ACK Delay of Initial acknowledgments and uses it for Handshake ones" do
    {Level::Initial => 112_500.microseconds, Level::Handshake => 107_500.microseconds}.each do |level, expected_smoothed|
      detection = new_loss_detection
      detection.record_packet_sent(level, sent_packet(0, 0.seconds))
      detection.record_packet_sent(level, sent_packet(1, 0.seconds))
      detection.process_acknowledgment(level, ack_of({0, 0}), 0.seconds, 100.milliseconds)
      # 200 ms with a reported 40 ms delay: 200 ms for Initial, 160 ms for
      # Handshake (not yet confirmed, so not capped at max_ack_delay).
      detection.process_acknowledgment(level, ack_of({0, 1}), 40.milliseconds, 200.milliseconds)
      detection.round_trip_time_estimator.smoothed_round_trip_time.should eq expected_smoothed
    end
  end

  it_satisfies "QUIC-9002-6.4-discard-space", "discards a space's records, removes their bytes from flight and resets the PTO backoff" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Initial, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Initial, sent_packet(1, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    detection.handle_loss_detection_timeout(1.second, is_amplification_blocked: false)
    detection.probe_timeout_count.should eq 1
    detection.congestion_controller.bytes_in_flight.should eq 3_600
    detection.discard_packet_number_space(Level::Initial)
    detection.congestion_controller.bytes_in_flight.should eq 1_200
    detection.list_of_unacknowledged_packets(Level::Initial).should be_empty
    detection.probe_timeout_count.should eq 0
    detection.loss_detection_deadline(is_amplification_blocked: false).should eq 999.milliseconds
  end

  it_satisfies "QUIC-MICA-sent-packet-records", "bounds sent-packet records per space, forgetting ack-only records first" do
    detection = new_loss_detection(max_sent_packet_records: 4)
    3.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    detection.record_packet_sent(Level::Handshake, sent_packet(3, 0.seconds, ack_eliciting: false))
    detection.has_room_for_an_ack_eliciting_packet?(Level::Handshake).should be_true
    detection.record_packet_sent(Level::Handshake, sent_packet(4, 0.seconds))
    detection.list_of_unacknowledged_packets(Level::Handshake).map(&.packet_number).should eq [0_u64, 1_u64, 2_u64, 4_u64]
    detection.has_room_for_an_ack_eliciting_packet?(Level::Handshake).should be_false
    detection.has_room_for_an_ack_eliciting_packet?(Level::Application).should be_true
    detection.record_packet_sent(Level::Handshake, sent_packet(5, 0.seconds, ack_eliciting: false))
    detection.list_of_unacknowledged_packets(Level::Handshake).size.should eq 4
    detection.process_acknowledgment(Level::Handshake, ack_of({0, 0}), 0.seconds, 10.milliseconds)
    detection.has_room_for_an_ack_eliciting_packet?(Level::Handshake).should be_true
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "establishes persistent congestion on the RFC's example and collapses the window" do
    # RFC 9002, section 7.6.3, shifted 1 s later so a prior RTT sample
    # (packet 0) exists; the RFC's t is 1 s + t here.
    controller = QUIC::NewRenoCongestionController.new
    detection = new_loss_detection(controller: controller)
    detection.peer_max_ack_delay = 100.milliseconds
    detection.confirm_handshake
    detection.record_packet_sent(Level::Application, sent_packet(0, seconds(0.6)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 0}), 0.seconds, seconds(1.0))
    detection.record_packet_sent(Level::Application, sent_packet(1, seconds(1.0)))
    detection.record_packet_sent(Level::Application, sent_packet(2, seconds(2.0)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 1}), 0.seconds, seconds(2.2))
    {3 => 3.0, 4 => 4.0, 5 => 5.0, 6 => 6.0, 7 => 7.0, 8 => 9.0, 9 => 13.0}.each do |packet_number, time_sent|
      detection.record_packet_sent(Level::Application, sent_packet(packet_number, seconds(time_sent)))
    end
    result = detection.process_acknowledgment(Level::Application, ack_of({9, 9}, {0, 1}), 0.seconds, seconds(13.2))
    result.list_of_lost_packets.map(&.packet_number).should eq (2_u64..8_u64).to_a
    # The persistent congestion duration with the RTT state at t = 12.2:
    # (462.5 ms + 4 * 337.5 ms + 100 ms) * 3, under the 7 s of lost packets.
    detection.persistent_congestion_duration.should eq 5_737_500.microseconds
    # Collapsed to the 2,400-byte minimum with the recovery period ended
    # (Appendix B.8), so the acknowledgment of packet 9 that follows grows
    # it by 1,200 in slow start.
    detection.congestion_controller.congestion_window.should eq 3_600
    controller.congestion_recovery_started_at.should be_nil
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "does not establish persistent congestion across an acknowledged packet or without a prior RTT sample" do
    controller = QUIC::NewRenoCongestionController.new
    detection = new_loss_detection(controller: controller)
    detection.peer_max_ack_delay = 100.milliseconds
    detection.confirm_handshake
    detection.record_packet_sent(Level::Application, sent_packet(0, seconds(0.6)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 0}), 0.seconds, seconds(1.0))
    detection.record_packet_sent(Level::Application, sent_packet(1, seconds(1.0)))
    detection.record_packet_sent(Level::Application, sent_packet(2, seconds(2.0)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 1}), 0.seconds, seconds(2.2))
    {3 => 3.0, 4 => 4.0, 5 => 5.0, 6 => 6.0, 7 => 7.0, 8 => 9.0, 9 => 13.0}.each do |packet_number, time_sent|
      detection.record_packet_sent(Level::Application, sent_packet(packet_number, seconds(time_sent)))
    end
    # Packet 5 is acknowledged in between: no run of lost packets spans
    # the duration.
    detection.process_acknowledgment(Level::Application, ack_of({5, 5}, {0, 1}), 0.seconds, seconds(6.5))
    detection.process_acknowledgment(Level::Application, ack_of({9, 9}, {5, 5}, {0, 1}), 0.seconds, seconds(13.2))
    # Two congestion events (14,400 to 7,200 to 3,600) and no collapse:
    # persistent congestion would have ended the recovery period.
    controller.congestion_window.should eq 3_600
    controller.congestion_recovery_started_at.should eq seconds(13.2)

    no_prior_sample = new_loss_detection
    no_prior_sample.confirm_handshake
    10.times { |packet_number| no_prior_sample.record_packet_sent(Level::Application, sent_packet(packet_number, seconds(packet_number.to_f64))) }
    no_prior_sample.process_acknowledgment(Level::Application, ack_of({9, 9}), 0.seconds, seconds(9.2))
    # One congestion event halves the window; nothing collapses it.
    no_prior_sample.congestion_controller.congestion_window.should eq 6_000
  end

  it_satisfies "QUIC-9000-13.4-ecn-counts", "records ACK_ECN counts per space and fails ECN validation on counts for a codepoint never sent" do
    detection = new_loss_detection
    4.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    detection.ecn_counts(Level::Handshake).should be_nil
    detection.process_acknowledgment(Level::Handshake, ack_of({1, 1}, ecn_counts: QUIC::EcnCounts.new(0_u64, 0_u64, 1_u64)), 0.seconds, 10.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq QUIC::EcnCounts.new(0_u64, 0_u64, 1_u64)
    detection.ecn_counts(Level::Initial).should be_nil
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::NotMarking
    # A reordered ACK frame (largest not raised) never fails validation.
    detection.process_acknowledgment(Level::Handshake, ack_of({0, 0}, ecn_counts: QUIC::EcnCounts.new(1_u64, 0_u64, 1_u64)), 0.seconds, 11.milliseconds)
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::NotMarking
    # This end sends only not-ECT packets, so an ECT(0) count fails it.
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}, ecn_counts: QUIC::EcnCounts.new(2_u64, 0_u64, 1_u64)), 0.seconds, 12.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq QUIC::EcnCounts.new(2_u64, 0_u64, 1_u64)
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::Failed
  end
end
