require "./support"

private alias Level = QUIC::EncryptionLevel

private def frames_of(list_of_packets : Array(QUICSpec::OpenedPacket), packet_type : QUIC::PacketType) : Array(QUIC::Frame)
  list_of_packets.select { |packet| packet.packet_type == packet_type }.flat_map(&.list_of_frames)
end

private def open_all(client : QUICSpec::FakeClient, list_of_datagrams : Array(Bytes)) : Array(QUICSpec::OpenedPacket)
  list_of_datagrams.flat_map { |datagram| client.open_datagram(datagram) }
end

private def reordering_client : QUICSpec::FakeClient
  QUICSpec::FakeClient.new.tap(&.accepts_reordered_crypto = true)
end

private def handshake_datagram(client : QUICSpec::FakeClient, list_of_frames : Array(QUIC::Frame)) : Bytes
  client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
  client.packet(Level::Handshake, list_of_frames)
end

# Returns the offsets of the CRYPTO frames *packet* carries.
private def crypto_offsets_of(packet : QUICSpec::OpenedPacket) : Array(UInt64)
  packet.list_of_frames.compact_map(&.as?(QUIC::CryptoFrame)).map(&.offset)
end

# Returns the {start, end} byte ranges of the CRYPTO frames *packet* carries.
private def crypto_ranges_of(packet : QUICSpec::OpenedPacket) : Array({UInt64, UInt64})
  packet.list_of_frames.compact_map(&.as?(QUIC::CryptoFrame)).map { |frame| {frame.offset, frame.offset + frame.crypto_data.size} }
end

# Starts a handshake with an 8,000-byte certificate, lets a client
# Handshake PING validate the address at 5 ms, and returns what the client
# opened of the server's Handshake packets.
private def start_with_validated_address(limits : QUIC::ConnectionLimits = QUIC::ConnectionLimits::PUBLIC_SERVER,
                                         certificate_bytesize : Int32 = 8_000) : {QUICSpec::FakeClient, QUIC::ServerConnection, Array(QUICSpec::OpenedPacket)}
  client, connection, _ = QUICSpec.start(limits, certificate_bytesize: certificate_bytesize, client: reordering_client)
  opened = open_all(client, QUICSpec.datagrams(connection))
  connection.receive_datagram(handshake_datagram(client, [QUIC::PingFrame.new] of QUIC::Frame), 5.milliseconds)
  opened.concat(open_all(client, QUICSpec.datagrams(connection, 5.milliseconds)))
  {client, connection, opened.select { |packet| packet.packet_type == QUIC::PacketType::Handshake }}
end

private def ack_of_handshake(*list_of_ranges : {Int32, Int32}) : QUIC::AckFrame
  ranges = list_of_ranges.to_a.map { |(smallest, largest)| {smallest.to_u64, largest.to_u64} }
  QUIC::AckFrame.from_list_of_packet_number_ranges(ranges, 0_u64)
end

# Sends the client's Handshake flight (an ACK of every Handshake packet it
# opened and its Finished) at *now*, which completes the handshake.
private def finish_handshake(client : QUICSpec::FakeClient, connection : QUIC::ServerConnection, now : Time::Span) : Nil
  connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake),
                                                          QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame), now)
end

describe "Mica::QUIC::ServerConnection loss recovery" do
  it_satisfies({"QUIC-9002-6.1.1-packet-threshold", "QUIC-9000-13.3-retransmit-as-new-frames"},
    "detects a lost Handshake packet by the packet threshold and resends its CRYPTO data in a new packet") do
    client, connection, handshake_packets = start_with_validated_address
    handshake_packets.size.should be >= 4
    lost_packet = handshake_packets.find! { |packet| packet.packet_number == 0 }
    lost_offsets = crypto_offsets_of(lost_packet)
    lost_offsets.should_not be_empty
    largest_sent = handshake_packets.max_of(&.packet_number)
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({1, 3})] of QUIC::Frame), 50.milliseconds)
    resent_packets = open_all(client, QUICSpec.datagrams(connection, 50.milliseconds))
    carrier = resent_packets.find! { |packet| crypto_offsets_of(packet).includes?(lost_offsets.first) }
    carrier.packet_type.should eq QUIC::PacketType::Handshake
    carrier.packet_number.should be > largest_sent
  end

  it_satisfies({"QUIC-9002-6.1.2-time-threshold", "QUIC-9000-13.3-retransmit-as-new-frames"},
    "detects a lost Handshake packet by the time threshold and resends it in a new packet number") do
    client, connection, handshake_packets = start_with_validated_address
    lost_offsets = crypto_offsets_of(handshake_packets.find! { |packet| packet.packet_number == 0 })
    largest_sent = handshake_packets.max_of(&.packet_number)
    # Packet 1 was sent at 0 ms; acknowledged at 50 ms it is a 50 ms sample.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({1, 1})] of QUIC::Frame), 50.milliseconds)
    QUICSpec.datagrams(connection, 50.milliseconds).each { |datagram| client.open_datagram(datagram) }
    connection.round_trip_time_estimator.latest_round_trip_time.should eq 50.milliseconds
    # Packet 0 is lost 9/8 * 50 ms after it was sent.
    connection.next_deadline.should eq 56_250.microseconds
    connection.handle_deadline(56_250.microseconds)
    resent_packets = open_all(client, QUICSpec.datagrams(connection, 56_250.microseconds))
    carrier = resent_packets.find! { |packet| crypto_offsets_of(packet).includes?(lost_offsets.first) }
    carrier.packet_type.should eq QUIC::PacketType::Handshake
    carrier.packet_number.should be > largest_sent
  end

  it_satisfies({"QUIC-9002-6.2-probe-resend", "QUIC-9002-6.2.4-probe-packets", "QUIC-9002-6.2.1-pto-backoff"},
    "fires the PTO, resends the unacknowledged flight as probes in new packets, backs off and resets on an ACK") do
    client, connection, _ = QUICSpec.start(client: reordering_client)
    first_flight = open_all(client, QUICSpec.datagrams(connection))
    first_initial = first_flight.find! { |packet| packet.packet_type == QUIC::PacketType::Initial }
    first_initial.list_of_frames.any?(QUIC::AckFrame).should be_true
    largest_initial = first_initial.packet_number
    connection.next_deadline.should eq 999.milliseconds
    connection.handle_deadline(998.milliseconds)
    connection.probe_timeout_count.should eq 0
    connection.handle_deadline(999.milliseconds)
    connection.probe_timeout_count.should eq 1
    probes = QUICSpec.datagrams(connection, 999.milliseconds)
    probes.size.should be <= QUIC::ServerConnection::PROBE_DATAGRAMS_PER_TIMEOUT
    probe_packets = open_all(client, probes)
    probe_packets.all? { |packet| packet.list_of_frames.any?(&.ack_eliciting?) }.should be_true
    initial_probe = probe_packets.find! { |packet| packet.packet_type == QUIC::PacketType::Initial }
    initial_probe.packet_number.should be > largest_initial
    crypto_offsets_of(initial_probe).should eq [0_u64]
    # RFC 9000, section 13.3: the lost packet's ACK frame is not resent;
    # nothing new arrived to acknowledge.
    initial_probe.list_of_frames.any?(QUIC::AckFrame).should be_false
    client.list_of_received_crypto_bytes[Level::Initial].size.should eq 94
    client.list_of_received_crypto_bytes[Level::Handshake].size.should eq 1_504
    # The probes spent the 3x allowance, so no PTO is armed until the
    # client's next datagram (a padded Initial PING) raises it.
    connection.next_deadline.should eq 10.seconds
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    connection.receive_datagram(client.initial_datagram([QUIC::PingFrame.new] of QUIC::Frame), 1.second)
    open_all(client, QUICSpec.datagrams(connection, 1.second))
    connection.probe_timeout_count.should eq 1
    # Doubled: the next PTO is 2 * 999 ms after the probes.
    connection.next_deadline.should eq 999.milliseconds + 1_998.milliseconds
    connection.handle_deadline(2_997.milliseconds)
    connection.probe_timeout_count.should eq 2
    QUICSpec.datagrams(connection, 2_997.milliseconds)
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 3_050.milliseconds)
    connection.probe_timeout_count.should eq 0
  end

  it_satisfies({"QUIC-9002-6.2.2.1-amplification-rearm", "QUIC-9000-8.1-amplification"},
    "arms no PTO while the anti-amplification limit blocks it, and runs an overdue PTO when bytes arrive") do
    client, connection, _ = QUICSpec.start(certificate_bytesize: 8_000, client: reordering_client)
    open_all(client, QUICSpec.datagrams(connection))
    connection.next_deadline.should eq 10.seconds
    connection.handle_deadline(2.seconds)
    connection.probe_timeout_count.should eq 0
    # A padded Initial with a PING lifts the limit at 2 s, after the 999 ms
    # PTO would have expired: it runs at once.
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    connection.receive_datagram(client.initial_datagram([QUIC::PingFrame.new] of QUIC::Frame), 2.seconds)
    connection.probe_timeout_count.should eq 1
    probes = open_all(client, QUICSpec.datagrams(connection, 2.seconds))
    probes.any? { |packet| !crypto_offsets_of(packet).empty? }.should be_true
  end

  it_satisfies({"QUIC-9000-13.3-handshake-done", "QUIC-9002-6.2.4-probe-packets", "QUIC-9002-6.2.1-pto-duration"},
    "resends a lost HANDSHAKE_DONE in a new packet on the Application Data PTO, and a PING once it is acknowledged") do
    client, connection, _ = QUICSpec.start(client: reordering_client)
    open_all(client, QUICSpec.datagrams(connection))
    finished = handshake_datagram(client, [client.ack_frame_for!(Level::Handshake),
                                           QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
    connection.receive_datagram(finished, 100.milliseconds)
    connection.handshake_complete?.should be_true
    connection.probe_timeout_count.should eq 0
    lost_done = QUICSpec.datagrams(connection, 100.milliseconds)
    lost_done.size.should eq 1
    # Application Data PTO: the base PTO plus the client's 25 ms
    # max_ack_delay (the default), from 100 ms.
    expected_deadline = 100.milliseconds + connection.round_trip_time_estimator.probe_timeout_base + 25.milliseconds
    connection.next_deadline.should eq expected_deadline
    connection.handle_deadline(expected_deadline)
    resent = open_all(client, QUICSpec.datagrams(connection, expected_deadline))
    resent.size.should eq 1
    resent.first.packet_number.should eq 1
    resent.first.list_of_frames.any?(QUIC::HandshakeDoneFrame).should be_true
    # The first HANDSHAKE_DONE arrives late and is acknowledged; packet 1
    # is still in flight, so the next PTO sends a PING, not HANDSHAKE_DONE.
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    ack_of_first = QUIC::AckFrame.new(0_u64, 0_u64, 0_u64)
    connection.receive_datagram(client.packet(Level::Application, [ack_of_first] of QUIC::Frame), expected_deadline + 10.milliseconds)
    second_deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(second_deadline)
    ping_packets = open_all(client, QUICSpec.datagrams(connection, second_deadline))
    ping_packets.size.should eq 1
    ping_packets.first.list_of_frames.any?(QUIC::PingFrame).should be_true
    ping_packets.first.list_of_frames.any?(QUIC::HandshakeDoneFrame).should be_false
  end

  it_satisfies({"QUIC-9002-7-ack-only-unblocked", "QUIC-9002-6.2.4-probe-packets"},
    "holds ack-eliciting packets to the congestion window, never an ACK-only packet, and lets probes exceed it") do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 30_000)
    controller = connection.congestion_controller
    controller.bytes_in_flight.should be <= controller.congestion_window
    controller.can_send?(1_200).should be_false
    client.list_of_received_crypto_bytes[Level::Handshake].size.should be < 30_004
    # A client PING is acknowledged at once, in a packet with only an ACK.
    in_flight_before = controller.bytes_in_flight
    connection.receive_datagram(handshake_datagram(client, [QUIC::PingFrame.new] of QUIC::Frame), 6.milliseconds)
    ack_only_datagrams = QUICSpec.datagrams(connection, 6.milliseconds)
    ack_only = open_all(client, ack_only_datagrams)
    ack_only.size.should eq 1
    ack_only.first.list_of_frames.all?(QUIC::AckFrame).should be_true
    # Its ACK frame fills the header protection sample, so it carries no
    # PADDING and is not in flight (RFC 9002, section 2).
    controller.bytes_in_flight.should eq in_flight_before
    # A PTO's probes go out although the window is full.
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    probes = QUICSpec.datagrams(connection, deadline)
    probes.size.should be > 0
    controller.bytes_in_flight.should be > controller.congestion_window - 1_200
  end

  it_satisfies "QUIC-9002-7.3.2-recovery-allowance", "lets one packet past a full window at the send opportunity that follows entering recovery, and no more" do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 30_000)
    controller = connection.congestion_controller
    # Packet 3 is acknowledged at 300 ms, when the pacer holds a full burst
    # again: packet 0 is lost, the window halves to 6,000 and bytes in
    # flight stay above it.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({3, 3})] of QUIC::Frame), 300.milliseconds)
    controller.congestion_window.should eq 6_000
    controller.can_send?(1_200).should be_false
    controller.has_a_recovery_packet_allowance?.should be_true
    in_flight_before = controller.bytes_in_flight
    list_of_datagrams = QUICSpec.datagrams(connection, 300.milliseconds)
    list_of_datagrams.size.should eq 1
    open_all(client, list_of_datagrams).count(&.list_of_frames.any?(&.ack_eliciting?)).should eq 1
    controller.bytes_in_flight.should eq in_flight_before + list_of_datagrams.first.size
    controller.bytes_in_flight.should be > controller.congestion_window
    controller.has_a_recovery_packet_allowance?.should be_false
    QUICSpec.datagrams(connection, 300.milliseconds).should be_empty
  end

  it_satisfies({"QUIC-9002-7.3.2-recovery-allowance", "QUIC-9002-7.7-pacing"},
    "never lets the recovery packet past a pacer that holds, and ends the allowance unspent") do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 30_000)
    controller = connection.congestion_controller
    # At 6 ms the window is full and the pacer's burst, spent at 5 ms, has
    # refilled by under one datagram. Packet 3 acknowledged loses packet 0:
    # the window halves and stays full, and the allowance is granted.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({3, 3})] of QUIC::Frame), 6.milliseconds)
    controller.congestion_window.should eq 6_000
    controller.can_send?(1_200).should be_false
    controller.has_a_recovery_packet_allowance?.should be_true
    # The pacer holds, so the recovery packet does not go, and the
    # allowance ends with the send opportunity.
    QUICSpec.datagrams(connection, 6.milliseconds).should be_empty
    controller.has_a_recovery_packet_allowance?.should be_false
  end

  it_satisfies({"QUIC-9002-7.3.2-recovery-allowance", "QUIC-9002-7.7-pacing"},
    "ends the recovery allowance with the send opportunity after the loss, and paces packets into the halved window and no further") do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 30_000)
    controller = connection.congestion_controller
    # At 5 ms, when the pacer's burst is spent, packets 3 to 9 are
    # acknowledged and 0 to 2 lost: the halved window has room.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({3, 9})] of QUIC::Frame), 5.milliseconds)
    controller.congestion_window.should eq 6_000
    controller.can_send?(1_200).should be_true
    controller.has_a_recovery_packet_allowance?.should be_true
    # The pacer holds: nothing goes, and the allowance ends unspent.
    QUICSpec.datagrams(connection, 5.milliseconds).should be_empty
    controller.has_a_recovery_packet_allowance?.should be_false
    # Later rounds, each at the pacer's deadline, fill the window and stop
    # there: no packet goes past it.
    rounds = 0
    while controller.can_send?(1_200)
      deadline = connection.next_deadline.should_not be_nil
      connection.handle_deadline(deadline)
      QUICSpec.datagrams(connection, deadline).size.should eq 1
      controller.bytes_in_flight.should be <= controller.congestion_window
      rounds += 1
    end
    rounds.should eq 5
    QUICSpec.datagrams(connection, connection.next_deadline.should_not be_nil).should be_empty
    controller.bytes_in_flight.should be <= controller.congestion_window
  end

  it_satisfies "QUIC-9002-6.2.4-probe-allowance-ends", "ends a PTO's probe allowance with its send opportunity, though a probe it allowed found nothing to send" do
    # A 12,052-byte certificate: ten datagrams fill the 12,000-byte window
    # and about 640 bytes of CRYPTO data wait.
    client, connection, _ = start_with_validated_address(certificate_bytesize: 12_052)
    controller = connection.congestion_controller
    controller.can_send?(1_200).should be_false
    # Packets 1 to 3 acknowledged and packet 0 lost by the packet threshold:
    # recovery begins at 300 ms and its one packet carries packet 0's data.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({1, 3})] of QUIC::Frame), 300.milliseconds)
    controller.congestion_window.should eq 6_000
    QUICSpec.datagrams(connection, 300.milliseconds).size.should eq 1
    controller.has_a_recovery_packet_allowance?.should be_false
    # The PTO allows two probes; the waiting data fits in the first, so
    # the second finds nothing ack-eliciting to send.
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    connection.probe_timeout_count.should eq 1
    probes = open_all(client, QUICSpec.datagrams(connection, deadline))
    probes.size.should eq 1
    probes.first.list_of_frames.any?(QUIC::CryptoFrame).should be_true
    # Packet 7 acknowledged: packet 4, sent before recovery began, is lost
    # with no new congestion event, and its CRYPTO data waits again.
    acknowledged_at = deadline + 10.milliseconds
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({7, 7})] of QUIC::Frame), acknowledged_at)
    controller.congestion_window.should eq 6_000
    controller.can_send?(1_200).should be_false
    in_flight_before = controller.bytes_in_flight
    # The window is full and the probes are over: nothing goes.
    QUICSpec.datagrams(connection, acknowledged_at).should be_empty
    controller.bytes_in_flight.should eq in_flight_before
  end

  it_satisfies "QUIC-9002-7.8-application-limited", "marks itself application limited only when no data waits and the window has room for another datagram" do
    # A 1,500-byte certificate: everything is sent and the window has room.
    _, small_connection, _ = start_with_validated_address(certificate_bytesize: 1_500)
    small_connection.congestion_controller.application_limited?.should be_true
    # A 30,000-byte certificate: data waits for the window.
    _, large_connection, _ = start_with_validated_address(certificate_bytesize: 30_000)
    large_connection.congestion_controller.application_limited?.should be_false
    # An 11,250-byte certificate: everything is sent and the 11,698 bytes in
    # flight leave no room for another 1,200-byte datagram in 12,000.
    client, full_connection, _ = start_with_validated_address(certificate_bytesize: 11_250)
    controller = full_connection.congestion_controller
    client.list_of_received_crypto_bytes[Level::Handshake].size.should eq 11_254
    controller.bytes_in_flight.should eq 11_698
    controller.application_limited?.should be_false
  end

  it_satisfies "QUIC-9002-7.8-application-limited", "counts data held back only by the sent-packet record bound as application limited" do
    limits = QUIC::ConnectionLimits.custom(max_sent_packet_records: 4)
    client, connection, handshake_packets = start_with_validated_address(limits)
    controller = connection.congestion_controller
    # Four records fill the bound while CRYPTO data waits and the window
    # has room: the window is not being used.
    handshake_packets.count(&.list_of_frames.any?(&.ack_eliciting?)).should eq 4
    client.list_of_received_crypto_bytes[Level::Handshake].size.should be < 8_004
    controller.can_send?(1_200).should be_true
    controller.application_limited?.should be_true
    # The bytes acknowledged then do not grow the window.
    window_before = controller.congestion_window
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 20.milliseconds)
    controller.congestion_window.should eq window_before
  end

  it_satisfies({"QUIC-9002-5.3-ack-delay", "QUIC-9002-6.2.1-pto-duration"},
    "decodes ACK Delay with the client's ack_delay_exponent and uses its max_ack_delay for the cap and the PTO") do
    client = reordering_client
    parameters = QUIC::TransportParameters.new(initial_source_connection_id: client.source_connection_id,
      max_idle_timeout_milliseconds: 20_000_u64, ack_delay_exponent: 4_u64, max_ack_delay_milliseconds: 40_u64)
    client, connection, _ = QUICSpec.start(client: client, client_hello: client.client_hello(parameters.encode))
    open_all(client, QUICSpec.datagrams(connection))
    # The Handshake flight sent at 0 ms is acknowledged at 100 ms: the first
    # sample, 100 ms. HANDSHAKE_DONE goes at 100 ms.
    finish_handshake(client, connection, 100.milliseconds)
    open_all(client, QUICSpec.datagrams(connection, 100.milliseconds))
    estimator = connection.round_trip_time_estimator
    estimator.smoothed_round_trip_time.should eq 100.milliseconds
    # Application Data PTO: 100 ms + 100 ms + 4 * 50 ms + the client's 40 ms.
    connection.next_deadline.should eq 440.milliseconds
    # ACK Delay 2,000 scaled by 2^4 is 32 ms (2^3 would give 16 ms, and the
    # 25 ms default max_ack_delay would cap it at 25 ms). The 200 ms sample
    # less 32 ms is 168 ms: smoothed_rtt = (7 * 100 + 168) / 8 = 108.5 ms.
    connection.receive_datagram(client.packet(Level::Application, [QUIC::AckFrame.new(0_u64, 2_000_u64, 0_u64)] of QUIC::Frame),
      300.milliseconds)
    estimator.latest_round_trip_time.should eq 200.milliseconds
    estimator.smoothed_round_trip_time.should eq 108_500.microseconds
  end

  it_satisfies({"QUIC-MICA-sent-packet-records", "QUIC-9002-6.2.4-probe-packets"},
    "sends PTO probes in a space whose sent-packet records are full") do
    limits = QUIC::ConnectionLimits.custom(max_sent_packet_records: 4)
    client, connection, handshake_packets = start_with_validated_address(limits)
    handshake_packets.count(&.list_of_frames.any?(&.ack_eliciting?)).should eq 4
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    connection.probe_timeout_count.should eq 1
    probes = open_all(client, QUICSpec.datagrams(connection, deadline))
    probes.count { |packet| packet.packet_type == QUIC::PacketType::Handshake && packet.list_of_frames.any?(&.ack_eliciting?) }.should eq 2
  end

  it_satisfies "QUIC-9000-13.3-retransmit-as-new-frames", "drops CRYPTO ranges queued by a probe once the packets that first carried them are acknowledged" do
    # An 11,250-byte certificate is all sent and fills the window, so the
    # PTO's two probes resend the start of the unacknowledged flight and
    # the rest waits for the window.
    client, connection, _ = start_with_validated_address(certificate_bytesize: 11_250)
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    probes = open_all(client, QUICSpec.datagrams(connection, deadline))
    probes.flat_map { |packet| crypto_offsets_of(packet) }.should eq [0_u64, 1_157_u64]
    connection.congestion_controller.can_send?(1_200).should be_false
    # The client acknowledges every packet: the queued ranges arrived the
    # first time, so nothing is resent.
    acknowledged_at = deadline + 10.milliseconds
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), acknowledged_at)
    connection.congestion_controller.bytes_in_flight.should eq 0
    QUICSpec.datagrams(connection, acknowledged_at).should be_empty
  end

  it_satisfies "QUIC-9000-13.3-retransmit-as-new-frames", "keeps the unacknowledged head and tail of a queued CRYPTO range when an acknowledgment covers its middle" do
    # As above, the PTO queues the whole unacknowledged flight and its two
    # probes resend the start; the rest waits for the window.
    client, connection, handshake_packets = start_with_validated_address(certificate_bytesize: 11_250)
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    probes = open_all(client, QUICSpec.datagrams(connection, deadline))
    queued_from = probes.flat_map { |packet| crypto_ranges_of(packet) }.max_of(&.[1])
    # Packets 0, 1 and 4 are acknowledged. Packet 4's range lies inside the
    # queued one, so the queue splits around it: the head before it and
    # the tail after it must still go, since the packets that first carried
    # them are unacknowledged and their records hold nothing to queue again.
    acknowledged_start, acknowledged_end = crypto_ranges_of(handshake_packets.find! { |packet| packet.packet_number == 4 }).first
    acknowledged_start.should be > queued_from
    acknowledged_at = deadline + 10.milliseconds
    ack = QUIC::AckFrame.from_list_of_packet_number_ranges([{4_u64, 4_u64}, {0_u64, 1_u64}], 0_u64)
    connection.receive_datagram(handshake_datagram(client, [ack] of QUIC::Frame), acknowledged_at)
    list_of_resent_ranges = open_all(client, QUICSpec.datagrams(connection, acknowledged_at)).flat_map { |packet| crypto_ranges_of(packet) }
    list_of_resent_ranges.first[0].should eq queued_from
    list_of_resent_ranges.any? { |(_, range_end)| range_end == acknowledged_start }.should be_true
    list_of_resent_ranges.any? { |(range_start, _)| range_start == acknowledged_end }.should be_true
    list_of_resent_ranges.none? { |(range_start, range_end)| range_start < acknowledged_end && range_end > acknowledged_start }.should be_true
  end

  it_satisfies "QUIC-MICA-sent-packet-records", "stops sending ack-eliciting packets in a space whose sent-packet records are full until some clear" do
    limits = QUIC::ConnectionLimits.custom(max_sent_packet_records: 4)
    client, connection, handshake_packets = start_with_validated_address(limits)
    handshake_packets.count(&.list_of_frames.any?(&.ack_eliciting?)).should eq 4
    connection.congestion_controller.can_send?(1_200).should be_true
    connection.receive_datagram(handshake_datagram(client, [QUIC::PingFrame.new] of QUIC::Frame), 10.milliseconds)
    ack_only = open_all(client, QUICSpec.datagrams(connection, 10.milliseconds))
    ack_only.size.should eq 1
    ack_only.first.list_of_frames.all?(QUIC::AckFrame).should be_true
    received_before = client.list_of_received_crypto_bytes[Level::Handshake].size
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 20.milliseconds)
    open_all(client, QUICSpec.datagrams(connection, 20.milliseconds))
    client.list_of_received_crypto_bytes[Level::Handshake].size.should be > received_before
  end

  it_satisfies "QUIC-9002-7.7-pacing", "paces ack-eliciting packets and reports the pacer's time as the next deadline" do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 60_000)
    # The client acknowledges everything: the window grows past the pacer's burst.
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 50.milliseconds)
    open_all(client, QUICSpec.datagrams(connection, 50.milliseconds))
    controller = connection.congestion_controller
    controller.can_send?(1_200).should be_true
    client.list_of_received_crypto_bytes[Level::Handshake].size.should be < 60_004
    deadline = connection.next_deadline.should_not be_nil
    deadline.should be > 50.milliseconds
    deadline.should be < 50.milliseconds + connection.round_trip_time_estimator.probe_timeout_base
    connection.handle_deadline(deadline)
    paced_datagrams = QUICSpec.datagrams(connection, deadline)
    paced_datagrams.size.should eq 1
    # The next datagram waits for the bytes just sent to drain at the
    # pacing rate, 1.25 * congestion_window / smoothed_rtt.
    rate = controller.pacing_rate_in_bytes_per_second(connection.round_trip_time_estimator.smoothed_round_trip_time)
    spacing = Time::Span.new(nanoseconds: (paced_datagrams.first.size / rate * 1_000_000_000).round.to_i64)
    next_deadline = connection.next_deadline.should_not be_nil
    (next_deadline - deadline - spacing).abs.should be <= 1.microsecond
    # A send opportunity at that time, with no event before it, sends.
    QUICSpec.datagrams(connection, next_deadline).size.should eq 1
  end

  it_satisfies "QUIC-9002-7.7-pacing", "moves the pacing deadline up as soon as an acknowledgment raises the pacing rate while the pacer holds" do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 60_000)
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 50.milliseconds)
    open_all(client, QUICSpec.datagrams(connection, 50.milliseconds))
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    open_all(client, QUICSpec.datagrams(connection, deadline)).size.should eq 1
    paced_deadline = connection.next_deadline.should_not be_nil
    # Halfway to it, the client acknowledges the packet just sent: the
    # window grows and the short sample lowers smoothed_rtt, so the rate
    # rises. The pacer still holds, and the rest of the wait drains at the
    # new rate.
    acknowledged_at = deadline + (paced_deadline - deadline) / 2
    controller = connection.congestion_controller
    rate_before = controller.pacing_rate_in_bytes_per_second(connection.round_trip_time_estimator.smoothed_round_trip_time)
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), acknowledged_at)
    controller.pacing_rate_in_bytes_per_second(connection.round_trip_time_estimator.smoothed_round_trip_time).should be > rate_before
    # The deadline moves up at once, before any send opportunity.
    earlier_deadline = connection.next_deadline.should_not be_nil
    earlier_deadline.should be > acknowledged_at
    earlier_deadline.should be < paced_deadline
    QUICSpec.datagrams(connection, acknowledged_at).should be_empty
    connection.next_deadline.should eq earlier_deadline
  end

  it_satisfies "QUIC-9002-7.7-pacing", "refills the pacer when a timer fires, so no pacing deadline is left in the past" do
    client, connection, _ = start_with_validated_address(certificate_bytesize: 60_000)
    connection.receive_datagram(handshake_datagram(client, [client.ack_frame_for!(Level::Handshake)] of QUIC::Frame), 50.milliseconds)
    open_all(client, QUICSpec.datagrams(connection, 50.milliseconds))
    # The datagram at 50 ms emptied the pacer with room left in the window
    # and data waiting: the pacer's deadline, just after 50 ms, is next.
    connection.congestion_controller.can_send?(1_200).should be_true
    pacing_deadline = connection.next_deadline.should_not be_nil
    pacing_deadline.should be < 60.milliseconds
    # No send opportunity comes until the PTO, long after the pacer
    # refilled. The PTO counts, and its probes wait for the next one.
    probe_timeout_at = 50.milliseconds + connection.round_trip_time_estimator.probe_timeout_base * 2
    connection.handle_deadline(probe_timeout_at)
    connection.probe_timeout_count.should eq 1
    # handle_deadline brought the pacer up to the timer's time, so no
    # deadline it reports is earlier than now (the expired PTO, its probes
    # unsent, is now). A pacer left at its last refill would report the
    # deadline from just after 50 ms, already past.
    next_deadline = connection.next_deadline.should_not be_nil
    next_deadline.should eq probe_timeout_at
    QUICSpec.datagrams(connection, probe_timeout_at).should_not be_empty
  end

  it_satisfies({"QUIC-MICA-sent-packet-records", "QUIC-9002-7.7-pacing"},
    "reports no pacing deadline while data waits only for the sent-packet record bound") do
    limits = QUIC::ConnectionLimits.custom(max_sent_packet_records: 10)
    client, connection, _ = start_with_validated_address(limits, certificate_bytesize: 60_000)
    controller = connection.congestion_controller
    # Packets 0 to 3 acknowledged at 6 ms free four records and grow the
    # window; the pacer, spent at 5 ms, lets four packets go one by one.
    connection.receive_datagram(handshake_datagram(client, [ack_of_handshake({0, 3})] of QUIC::Frame), 6.milliseconds)
    QUICSpec.datagrams(connection, 6.milliseconds).should be_empty
    sent_at = 6.milliseconds
    4.times do
      sent_at = connection.next_deadline.should_not be_nil
      connection.handle_deadline(sent_at)
      QUICSpec.datagrams(connection, sent_at).size.should eq 1
    end
    # Ten records are full, the window has room and the pacer holds. The
    # data waits for an acknowledgment, so the next deadline is the loss
    # timer's, not the pacer's (which is well under a millisecond away).
    controller.can_send?(1_200).should be_true
    next_deadline = connection.next_deadline.should_not be_nil
    (next_deadline - sent_at).should be > 1.millisecond
  end

  it_satisfies "QUIC-9000-13.3-handshake-done", "sends no HANDSHAKE_DONE a PTO queued again once the first one is acknowledged" do
    client, connection, _ = QUICSpec.start(client: reordering_client)
    open_all(client, QUICSpec.datagrams(connection))
    finish_handshake(client, connection, 100.milliseconds)
    QUICSpec.datagrams(connection, 100.milliseconds).size.should eq 1
    # The PTO queues HANDSHAKE_DONE again; before the probe goes, the
    # client acknowledges packet 0, which carried the first one.
    deadline = connection.next_deadline.should_not be_nil
    connection.handle_deadline(deadline)
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    connection.receive_datagram(client.packet(Level::Application, [QUIC::AckFrame.new(0_u64, 0_u64, 0_u64)] of QUIC::Frame), deadline)
    list_of_frames = open_all(client, QUICSpec.datagrams(connection, deadline)).flat_map(&.list_of_frames)
    list_of_frames.any?(QUIC::HandshakeDoneFrame).should be_false
  end

  it_satisfies "QUIC-9000-10.1-idle-timeout", "restarts the idle timer when it sends an ack-eliciting packet" do
    limits = QUIC::ConnectionLimits.custom(max_idle_timeout: 1.second)
    client, connection, _ = QUICSpec.start(limits, client: reordering_client)
    open_all(client, QUICSpec.datagrams(connection))
    finish_handshake(client, connection, 100.milliseconds)
    # HANDSHAKE_DONE, ack-eliciting, goes at 150 ms; its PTO (325 ms)
    # expires at 475 ms and the probe goes then.
    QUICSpec.datagrams(connection, 150.milliseconds).size.should eq 1
    connection.next_deadline.should eq 475.milliseconds
    connection.handle_deadline(475.milliseconds)
    QUICSpec.datagrams(connection, 475.milliseconds).size.should eq 1
    # The probe restarted the idle timer at 475 ms (to 1,475 ms), so the
    # doubled PTO at 1,125 ms comes first; from the client's last packet at
    # 100 ms the idle timeout would have come at 1,100 ms.
    connection.next_deadline.should eq 1_125.milliseconds
  end

  it_satisfies "QUIC-9000-10.1-idle-timeout-pto", "holds the idle timeout to at least three times the current PTO" do
    limits = QUIC::ConnectionLimits.custom(max_idle_timeout: 300.milliseconds)
    client, connection, _ = QUICSpec.start(limits, client: reordering_client)
    open_all(client, QUICSpec.datagrams(connection))
    finish_handshake(client, connection, 100.milliseconds)
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    QUICSpec.datagrams(connection, 150.milliseconds).each { |datagram| client.open_datagram(datagram) }
    connection.receive_datagram(client.packet(Level::Application, [client.ack_frame_for!(Level::Application)] of QUIC::Frame), 160.milliseconds)
    connection.probe_timeout_count.should eq 0
    # Nothing is in flight; the current PTO is over 100 ms, so the 300 ms
    # idle timeout is raised to three PTOs from the last activity.
    current_probe_timeout = connection.round_trip_time_estimator.probe_timeout_base + QUIC::LossDetection::DEFAULT_MAX_ACK_DELAY
    (current_probe_timeout * 3).should be > 300.milliseconds
    connection.next_deadline.should eq 160.milliseconds + current_probe_timeout * 3
    connection.handle_deadline(160.milliseconds + 300.milliseconds)
    connection.closed?.should be_false
    connection.handle_deadline(160.milliseconds + current_probe_timeout * 3)
    connection.closed?.should be_true
  end

  it_satisfies "QUIC-9000-13.4-ecn-counts", "records the ECN counts a client reports, fails validation on ECT(0) counts, and keeps the connection open" do
    client, connection, _ = start_with_validated_address
    connection.ecn_counts(Level::Handshake).should be_nil
    counts = QUIC::EcnCounts.new(3_u64, 0_u64, 0_u64)
    ack = client.ack_frame_for!(Level::Handshake, counts)
    connection.receive_datagram(handshake_datagram(client, [ack] of QUIC::Frame), 30.milliseconds)
    connection.ecn_counts(Level::Handshake).should eq counts
    connection.ecn_validation_outcome.should eq QUIC::EcnValidationOutcome::Failed
    connection.closed?.should be_false
  end

  it_satisfies "QUIC-9002-7.7-pacer-burst", "refuses a congestion controller whose max_datagram_size differs from the datagrams it sends" do
    expect_raises(ArgumentError, /1500-byte datagrams/) do
      QUICSpec.start(congestion_controller: QUIC::NewRenoCongestionController.new(1_500))
    end
  end

  it_satisfies "QUIC-9001-4.8-transport-error-code", "closes with the transport error code a handshake failure names, PROTOCOL_VIOLATION here" do
    client = QUICSpec::FakeClient.new
    datagram = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame)
    connection = QUIC::ServerConnection.new(datagram, limits: QUIC::ConnectionLimits::PUBLIC_SERVER, now: Time::Span.zero,
      local_connection_id: QUICSpec::LOCAL_CONNECTION_ID, initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new) do |parameters|
      QUICSpec::FakeHandshakeDriver.new(parameters).tap do |driver|
        driver.alert_to_fail_with = 109_u8
        driver.transport_error_code_to_fail_with = QUIC::TransportErrorCode::ProtocolViolation.value
      end
    end
    event = connection.take_list_of_events.compact_map(&.as?(QUIC::ConnectionClosed)).first
    event.transport_error_code.should eq QUIC::TransportErrorCode::ProtocolViolation
    close_frame = QUICSpec.connection_close_in(client, QUICSpec.datagrams(connection))
    close_frame.error_code.should eq 0x0a
    QUIC::HandshakeFailure.new(40_u8).transport_error_code.should eq 0x0128
  end
end
