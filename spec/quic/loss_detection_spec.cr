require "./support"

private alias Level = QUIC::EncryptionLevel

private def sent_packet(packet_number : Int, time_sent : Time::Span, ack_eliciting : Bool = true,
                        in_flight : Bool = ack_eliciting) : QUIC::SentPacket
  QUIC::SentPacket.new(packet_number.to_u64, time_sent, 1_200, ack_eliciting: ack_eliciting, in_flight: in_flight)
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

# The RFC 9002 section 7.6.3 example, shifted 1 s later so a prior RTT
# sample (packet 0) exists: packets 0 and 1 acknowledged by 2.2 s, then
# packets 2 to 8 sent at 2, 3, 4, 5, 6, 7 and 9 s and packet 9 at 13 s.
# *ack_eliciting_by_packet_number* makes some of packets 2 to 9 ACK-only.
private def persistent_congestion_example(ack_eliciting_by_packet_number : Hash(Int32, Bool) = {} of Int32 => Bool) : {QUIC::LossDetection, QUIC::NewRenoCongestionController}
  controller = QUIC::NewRenoCongestionController.new
  detection = new_loss_detection(controller: controller)
  detection.peer_max_ack_delay = 100.milliseconds
  detection.confirm_handshake
  detection.record_packet_sent(Level::Application, sent_packet(0, seconds(0.6)))
  detection.process_acknowledgment(Level::Application, ack_of({0, 0}), 0.seconds, seconds(1.0))
  detection.record_packet_sent(Level::Application, sent_packet(1, seconds(1.0)))
  {2 => 2.0, 3 => 3.0, 4 => 4.0, 5 => 5.0, 6 => 6.0, 7 => 7.0, 8 => 9.0, 9 => 13.0}.each do |packet_number, time_sent|
    is_ack_eliciting = ack_eliciting_by_packet_number.fetch(packet_number, true)
    detection.record_packet_sent(Level::Application, sent_packet(packet_number, seconds(time_sent), ack_eliciting: is_ack_eliciting))
    detection.process_acknowledgment(Level::Application, ack_of({0, 1}), 0.seconds, seconds(2.2)) if packet_number == 2
  end
  {detection, controller}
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
    deadline = detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false)
    deadline.should eq 11_250.microseconds
    # The time threshold timer runs even while the amplification limit holds.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: true).should eq 11_250.microseconds
    detection.handle_loss_detection_timeout(11.milliseconds, does_the_amplification_limit_block_sending: false).should be_nil
    expired = detection.handle_loss_detection_timeout(11_250.microseconds, does_the_amplification_limit_block_sending: false)
    expired = expired.should_not be_nil
    expired.has_the_probe_timeout_expired?.should be_false
    expired.level.should eq Level::Handshake
    expired.list_of_lost_packets.map(&.packet_number).should eq [1_u64, 2_u64]
    # Packet 4 is above the largest acknowledged: only the PTO covers it.
    detection.list_of_unacknowledged_packets(Level::Handshake).map(&.packet_number).should eq [4_u64]
    # PTO from the 10 ms sample: 10 ms + 4 * 5 ms after packet 4 was sent.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 30.milliseconds
  end

  it_satisfies "QUIC-9002-6.1.2-time-threshold", "arms the loss timer for the earliest of the packets waiting on the time threshold" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(1, 1.millisecond))
    detection.record_packet_sent(Level::Handshake, sent_packet(2, 2.milliseconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(3, 2.milliseconds))
    # RTT 10 ms, loss delay 11.25 ms: packet 0 is lost by the packet
    # threshold, and packet 1 (due at 12.25 ms) comes before packet 2.
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}), 0.seconds, 12.milliseconds)
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 12_250.microseconds
    expired = detection.handle_loss_detection_timeout(12_250.microseconds, does_the_amplification_limit_block_sending: false).should_not be_nil
    expired.list_of_lost_packets.map(&.packet_number).should eq [1_u64]
    # The lost packet leaves flight: packet 2 alone remains.
    detection.congestion_controller.bytes_in_flight.should eq 1_200
  end

  it_satisfies "QUIC-9002-6.1.2-time-threshold", "arms the loss timer for the space whose loss time comes first" do
    detection = new_loss_detection
    # Both spaces get a 10 ms sample at 25 ms (loss delay 11.25 ms); the
    # Handshake packet 1 is due at 25.25 ms, the Initial one at 26.25 ms.
    {Level::Initial => 15.milliseconds, Level::Handshake => 14.milliseconds}.each do |level, second_packet_sent_at|
      detection.record_packet_sent(level, sent_packet(0, 0.seconds))
      detection.record_packet_sent(level, sent_packet(1, second_packet_sent_at))
      detection.record_packet_sent(level, sent_packet(2, 15.milliseconds))
      detection.record_packet_sent(level, sent_packet(3, 15.milliseconds))
    end
    detection.process_acknowledgment(Level::Initial, ack_of({3, 3}), 0.seconds, 25.milliseconds)
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}), 0.seconds, 25.milliseconds)
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 25_250.microseconds
    expired = detection.handle_loss_detection_timeout(25_250.microseconds, does_the_amplification_limit_block_sending: false).should_not be_nil
    expired.level.should eq Level::Handshake
    expired.list_of_lost_packets.map(&.packet_number).should eq [1_u64]
  end

  it_satisfies({"QUIC-9002-6.1.2-time-threshold", "QUIC-9002-6.2.1-pto-spaces"}, "breaks a tie between spaces in favor of the earlier space, for the loss time and for the PTO") do
    # PTO: Initial and Handshake packets sent at the same time expire
    # together; GetPtoTimeAndSpace keeps the first space (Appendix A.8).
    probe_detection = new_loss_detection
    probe_detection.record_packet_sent(Level::Initial, sent_packet(0, 0.seconds))
    probe_detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    probe_expired = probe_detection.handle_loss_detection_timeout(999.milliseconds, does_the_amplification_limit_block_sending: false).should_not be_nil
    probe_expired.level.should eq Level::Initial
    # Loss time: the same packets and acknowledgments in both spaces give
    # the same loss time; GetLossTimeAndSpace keeps the first space.
    detection = new_loss_detection
    {Level::Initial, Level::Handshake}.each do |level|
      detection.record_packet_sent(level, sent_packet(0, 0.seconds))
      3.times { |index| detection.record_packet_sent(level, sent_packet(index + 1, 15.milliseconds)) }
    end
    detection.process_acknowledgment(Level::Initial, ack_of({3, 3}), 0.seconds, 25.milliseconds)
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}), 0.seconds, 25.milliseconds)
    loss_expired = detection.handle_loss_detection_timeout(26_250.microseconds, does_the_amplification_limit_block_sending: false).should_not be_nil
    loss_expired.has_the_probe_timeout_expired?.should be_false
    loss_expired.level.should eq Level::Initial
  end

  it_satisfies({"QUIC-9002-6.2.1-pto-backoff", "QUIC-9002-6.2.1-pto-spaces"}, "arms the PTO on the earliest space, doubles it on each expiry and resets it on an acknowledgment") do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Initial, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 100.milliseconds))
    # Application Data's PTO is not armed before confirmation.
    detection.record_packet_sent(Level::Application, sent_packet(0, 50.milliseconds))
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 999.milliseconds
    # RFC 9002, section 6.2.2.1: no PTO while the amplification limit blocks.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: true).should be_nil
    expired = detection.handle_loss_detection_timeout(999.milliseconds, does_the_amplification_limit_block_sending: false).should_not be_nil
    expired.has_the_probe_timeout_expired?.should be_true
    expired.level.should eq Level::Initial
    detection.probe_timeout_count.should eq 1
    # Doubled: 0 + 1,998 ms for Initial, 100 + 1,998 ms for Handshake.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 1_998.milliseconds
    detection.handle_loss_detection_timeout(1_998.milliseconds, does_the_amplification_limit_block_sending: false)
    detection.probe_timeout_count.should eq 2
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 999.milliseconds * 4
    detection.process_acknowledgment(Level::Initial, ack_of({0, 0}), 0.seconds, 4.seconds)
    detection.probe_timeout_count.should eq 0
  end

  it_satisfies "QUIC-9002-6.2.1-pto-duration", "adds max_ack_delay only for Application Data, which is armed only once the handshake is confirmed" do
    detection = new_loss_detection
    detection.peer_max_ack_delay = 40.milliseconds
    detection.record_packet_sent(Level::Application, sent_packet(0, 10.milliseconds))
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should be_nil
    detection.confirm_handshake
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 10.milliseconds + 999.milliseconds + 40.milliseconds
    detection.handle_loss_detection_timeout(2.seconds, does_the_amplification_limit_block_sending: false)
    detection.probe_timeout_count.should eq 1
    # Backoff doubles max_ack_delay as well.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 10.milliseconds + (999.milliseconds + 40.milliseconds) * 2
    # Confirming the handshake leaves the backoff alone (RFC 9002 resets it
    # only on an acknowledgment and on discarding keys).
    detection.confirm_handshake
    detection.probe_timeout_count.should eq 1
  end

  it_satisfies "QUIC-9002-5.1-rtt-sample", "takes no RTT sample from an ACK frame that newly acknowledges no ack-eliciting packet" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(1, 10.milliseconds, ack_eliciting: false))
    # The largest acknowledged, packet 1, is newly acknowledged but carried
    # only ACK frames.
    result = detection.process_acknowledgment(Level::Handshake, ack_of({1, 1}), 0.seconds, 100.milliseconds)
    result.list_of_newly_acknowledged_packets.map(&.packet_number).should eq [1_u64]
    detection.round_trip_time_estimator.has_a_sample?.should be_false
    detection.round_trip_time_estimator.latest_round_trip_time.should eq Time::Span.zero
  end

  it_satisfies "QUIC-9002-5.1-rtt-sample", "takes no RTT sample from an ACK frame whose largest acknowledged packet was acknowledged before" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(1, 0.seconds))
    detection.process_acknowledgment(Level::Handshake, ack_of({1, 1}), 0.seconds, 100.milliseconds)
    detection.round_trip_time_estimator.latest_round_trip_time.should eq 100.milliseconds
    # Packet 0 is newly acknowledged and ack-eliciting, but the frame's
    # largest acknowledged, packet 1, is not newly acknowledged.
    result = detection.process_acknowledgment(Level::Handshake, ack_of({0, 1}), 0.seconds, 300.milliseconds)
    result.list_of_newly_acknowledged_packets.map(&.packet_number).should eq [0_u64]
    detection.round_trip_time_estimator.latest_round_trip_time.should eq 100.milliseconds
    detection.round_trip_time_estimator.smoothed_round_trip_time.should eq 100.milliseconds
  end

  it_satisfies "QUIC-9002-6.2.1-pto-duration", "times the PTO from the last ack-eliciting packet, not a later padded packet without ack-eliciting frames" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds))
    # In flight (it carries PADDING) but not ack-eliciting.
    detection.record_packet_sent(Level::Handshake, sent_packet(1, 500.milliseconds, ack_eliciting: false, in_flight: true))
    detection.congestion_controller.bytes_in_flight.should eq 2_400
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 999.milliseconds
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
    detection.handle_loss_detection_timeout(1.second, does_the_amplification_limit_block_sending: false)
    detection.probe_timeout_count.should eq 1
    detection.congestion_controller.bytes_in_flight.should eq 3_600
    detection.discard_packet_number_space(Level::Initial)
    detection.congestion_controller.bytes_in_flight.should eq 1_200
    detection.list_of_unacknowledged_packets(Level::Initial).should be_empty
    detection.probe_timeout_count.should eq 0
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 999.milliseconds
  end

  it_satisfies "QUIC-9002-6.4-discard-space", "resets the loss timer of a discarded space, so the deadline falls back to the PTO of the spaces left" do
    detection = new_loss_detection
    detection.record_packet_sent(Level::Initial, sent_packet(0, 0.seconds))
    detection.record_packet_sent(Level::Initial, sent_packet(1, 0.seconds))
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 50.milliseconds))
    # Packet 1 acknowledged at 100 ms: packet 0 is lost 9/8 * 100 ms after
    # it was sent, so Initial's loss timer is armed for 112.5 ms.
    detection.process_acknowledgment(Level::Initial, ack_of({1, 1}), 0.seconds, 100.milliseconds)
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 112_500.microseconds
    detection.discard_packet_number_space(Level::Initial)
    # Handshake's PTO: 50 ms + 100 ms + 4 * 50 ms.
    detection.loss_detection_deadline(does_the_amplification_limit_block_sending: false).should eq 350.milliseconds
    detection.handle_loss_detection_timeout(112_500.microseconds, does_the_amplification_limit_block_sending: false).should be_nil
  end

  it_satisfies "QUIC-MICA-sent-packet-records", "accepts a bound of one record and refuses a bound below it" do
    new_loss_detection(max_sent_packet_records: 1).max_sent_packet_records.should eq 1
    expect_raises(ArgumentError, /max_sent_packet_records/) { new_loss_detection(max_sent_packet_records: 0) }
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

  it_satisfies "QUIC-MICA-sent-packet-records", "never forgets or leaves unrecorded a packet in flight, so bytes in flight stay exact at the bound" do
    detection = new_loss_detection(max_sent_packet_records: 4)
    # A padded ACK-only packet is in flight though not ack-eliciting.
    detection.record_packet_sent(Level::Handshake, sent_packet(0, 0.seconds, ack_eliciting: false, in_flight: true))
    3.times { |index| detection.record_packet_sent(Level::Handshake, sent_packet(index + 1, 0.seconds)) }
    detection.congestion_controller.bytes_in_flight.should eq 4_800
    # Its record cannot be forgotten, so the space has no room.
    detection.has_room_for_an_ack_eliciting_packet?(Level::Handshake).should be_false
    # Another padded packet past the bound is still recorded and counted.
    detection.record_packet_sent(Level::Handshake, sent_packet(4, 0.seconds, ack_eliciting: false, in_flight: true))
    detection.list_of_unacknowledged_packets(Level::Handshake).map(&.packet_number).should eq (0_u64..4_u64).to_a
    detection.congestion_controller.bytes_in_flight.should eq 6_000
    # An ACK-only packet that is not in flight needs no record.
    detection.record_packet_sent(Level::Handshake, sent_packet(5, 0.seconds, ack_eliciting: false))
    detection.list_of_unacknowledged_packets(Level::Handshake).size.should eq 5
    # Acknowledging them takes their bytes out of flight exactly.
    detection.process_acknowledgment(Level::Handshake, ack_of({0, 4}), 0.seconds, 10.milliseconds)
    detection.congestion_controller.bytes_in_flight.should eq 0
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "establishes persistent congestion on the RFC's example and collapses the window" do
    detection, controller = persistent_congestion_example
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

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "does not establish persistent congestion when the lost packets are exactly the duration apart" do
    controller = QUIC::NewRenoCongestionController.new
    detection = new_loss_detection(controller: controller)
    detection.peer_max_ack_delay = 100.milliseconds
    detection.confirm_handshake
    # First sample 400 ms: the duration is (400 + 4 * 200 + 100) ms * 3.
    detection.record_packet_sent(Level::Application, sent_packet(0, seconds(0.6)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 0}), 0.seconds, seconds(1.0))
    detection.persistent_congestion_duration.should eq 3_900.milliseconds
    detection.record_packet_sent(Level::Application, sent_packet(1, seconds(2.0)))
    detection.record_packet_sent(Level::Application, sent_packet(2, seconds(5.9)))
    detection.record_packet_sent(Level::Application, sent_packet(3, seconds(6.0)))
    detection.record_packet_sent(Level::Application, sent_packet(4, seconds(6.0)))
    # Packet 5 carries only ACK frames, so acknowledging it takes no RTT
    # sample and leaves the duration as it was.
    detection.record_packet_sent(Level::Application, sent_packet(5, seconds(6.0), ack_eliciting: false))
    result = detection.process_acknowledgment(Level::Application, ack_of({5, 5}), 0.seconds, seconds(6.1))
    result.list_of_lost_packets.map(&.packet_number).should eq [1_u64, 2_u64]
    detection.persistent_congestion_duration.should eq 3_900.milliseconds
    # 3.9 s apart does not exceed 3.9 s (section 7.6.2): the 13,200-byte
    # window (grown by packet 0) is halved, not collapsed to 2,400.
    controller.congestion_window.should eq 6_600
    controller.congestion_recovery_started_at.should eq seconds(6.1)
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "counts only packets sent after the first RTT sample, not one sent at the same instant" do
    controller = QUIC::NewRenoCongestionController.new
    detection = new_loss_detection(controller: controller)
    detection.peer_max_ack_delay = 100.milliseconds
    detection.confirm_handshake
    # The first sample is taken at 1.0 s; the duration is 3.9 s.
    detection.record_packet_sent(Level::Application, sent_packet(0, seconds(0.6)))
    detection.process_acknowledgment(Level::Application, ack_of({0, 0}), 0.seconds, seconds(1.0))
    # Packet 1 leaves at 1.0 s, as the sample is taken; packet 2 4 s later.
    detection.record_packet_sent(Level::Application, sent_packet(1, seconds(1.0)))
    detection.record_packet_sent(Level::Application, sent_packet(2, seconds(5.0)))
    detection.record_packet_sent(Level::Application, sent_packet(3, seconds(6.0)))
    detection.record_packet_sent(Level::Application, sent_packet(4, seconds(6.0)))
    detection.record_packet_sent(Level::Application, sent_packet(5, seconds(6.0), ack_eliciting: false))
    result = detection.process_acknowledgment(Level::Application, ack_of({5, 5}), 0.seconds, seconds(6.1))
    result.list_of_lost_packets.map(&.packet_number).should eq [1_u64, 2_u64]
    # Packet 1 was not sent after the sample: no persistent congestion.
    controller.congestion_window.should eq 6_600
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "does not establish persistent congestion across a packet the same ACK frame acknowledges" do
    detection, controller = persistent_congestion_example
    # One ACK frame acknowledges packet 5 between the lost packets 2 to 4
    # and 6 to 8. Packets 2 and 8 are 7 s apart, over the 5.7375 s
    # duration, but each run of unacknowledged lost packets is shorter.
    result = detection.process_acknowledgment(Level::Application, ack_of({9, 9}, {5, 5}, {0, 1}), 0.seconds, seconds(13.2))
    result.list_of_lost_packets.map(&.packet_number).should eq [2_u64, 3_u64, 4_u64, 6_u64, 7_u64, 8_u64]
    detection.persistent_congestion_duration.should eq 5_737_500.microseconds
    # One congestion event and no collapse: persistent congestion would
    # have ended the recovery period and set the window to 2,400.
    controller.congestion_window.should eq 7_200
    controller.congestion_recovery_started_at.should eq seconds(13.2)
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "does not establish persistent congestion from lost packets that are not ack-eliciting" do
    # Packets 2 and 8, 7 s apart, carry only ACK frames; the ack-eliciting
    # packets 3 to 7 between them span 4 s, under the duration.
    detection, controller = persistent_congestion_example({2 => false, 8 => false})
    result = detection.process_acknowledgment(Level::Application, ack_of({9, 9}, {0, 1}), 0.seconds, seconds(13.2))
    result.list_of_lost_packets.map(&.packet_number).should eq (2_u64..8_u64).to_a
    detection.persistent_congestion_duration.should eq 5_737_500.microseconds
    controller.congestion_window.should eq 7_200
    controller.congestion_recovery_started_at.should eq seconds(13.2)
  end

  it_satisfies "QUIC-9002-7.6-persistent-congestion", "does not establish persistent congestion without a prior RTT sample" do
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
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}, ecn_counts: QUIC::EcnCounts.new(1_u64, 0_u64, 2_u64)), 0.seconds, 12.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq QUIC::EcnCounts.new(1_u64, 0_u64, 2_u64)
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::Failed
  end

  it_satisfies "QUIC-9000-13.4-ecn-counts", "fails ECN validation on an ECT(1) count, a codepoint this end never sends" do
    detection = new_loss_detection
    2.times { |packet_number| detection.record_packet_sent(Level::Application, sent_packet(packet_number, 0.seconds)) }
    detection.process_acknowledgment(Level::Application, ack_of({0, 1}, ecn_counts: QUIC::EcnCounts.new(0_u64, 1_u64, 0_u64)), 0.seconds, 10.milliseconds)
    detection.ecn_counts(Level::Application).should eq QUIC::EcnCounts.new(0_u64, 1_u64, 0_u64)
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::Failed
  end
  it_satisfies "QUIC-9000-13.4.2.1-reordered-ack-ecn", "records a reordered ACK frame's first ECN counts without failing validation" do
    detection = new_loss_detection
    2.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    # The first ACK frame raises the largest acknowledged and carries no
    # ECN counts.
    detection.process_acknowledgment(Level::Handshake, ack_of({1, 1}), 0.seconds, 10.milliseconds)
    detection.ecn_counts(Level::Handshake).should be_nil
    # A reordered ACK frame, the first with counts, has an ECT(0) count
    # that would fail validation had it raised the largest acknowledged.
    reordered_counts = QUIC::EcnCounts.new(1_u64, 0_u64, 0_u64)
    detection.process_acknowledgment(Level::Handshake, ack_of({0, 0}, ecn_counts: reordered_counts), 0.seconds, 11.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq reordered_counts
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::NotMarking
  end
  it_satisfies "QUIC-9000-13.4.2.1-reordered-ack-ecn", "keeps the newer ECN counts when a reordered ACK frame carries older ones" do
    detection = new_loss_detection
    4.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    newer_counts = QUIC::EcnCounts.new(0_u64, 0_u64, 2_u64)
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}, ecn_counts: newer_counts), 0.seconds, 10.milliseconds)
    detection.process_acknowledgment(Level::Handshake, ack_of({1, 1}, ecn_counts: QUIC::EcnCounts.new(0_u64, 0_u64, 1_u64)), 0.seconds, 11.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq newer_counts
  end
  it_satisfies "QUIC-9000-13.4.2.1-reordered-ack-ecn", "does not validate the ECN counts of an ACK frame whose largest acknowledged equals the one before" do
    detection = new_loss_detection
    4.times { |packet_number| detection.record_packet_sent(Level::Handshake, sent_packet(packet_number, 0.seconds)) }
    first_counts = QUIC::EcnCounts.new(0_u64, 0_u64, 0_u64)
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}, ecn_counts: first_counts), 0.seconds, 10.milliseconds)
    # The same largest, 3, newly acknowledging packet 1: not an increase,
    # so its ECT(0) count is neither recorded nor validated.
    detection.process_acknowledgment(Level::Handshake, ack_of({3, 3}, {1, 1}, ecn_counts: QUIC::EcnCounts.new(1_u64, 0_u64, 0_u64)), 0.seconds, 11.milliseconds)
    detection.ecn_counts(Level::Handshake).should eq first_counts
    detection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::NotMarking
  end
end
