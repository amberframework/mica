require "./support"

private alias Level = QUIC::EncryptionLevel

private def frames_of(list_of_packets : Array(QUICSpec::OpenedPacket), packet_type : QUIC::PacketType) : Array(QUIC::Frame)
  list_of_packets.select { |packet| packet.packet_type == packet_type }.flat_map(&.list_of_frames)
end

private def closed_events(connection : QUIC::ServerConnection) : Array(QUIC::ConnectionClosed)
  connection.take_list_of_events.compact_map(&.as?(QUIC::ConnectionClosed))
end

private def handshake_packet(client : QUICSpec::FakeClient, list_of_frames : Array(QUIC::Frame),
                             first_byte_bits : UInt8 = 0_u8) : Bytes
  client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
  client.packet(Level::Handshake, list_of_frames, first_byte_bits: first_byte_bits)
end

private def expect_closed_with(connection : QUIC::ServerConnection, client : QUICSpec::FakeClient,
                               code : QUIC::TransportErrorCode) : Nil
  event = closed_events(connection).first
  event.closed_by_peer?.should be_false
  event.transport_error_code.should eq code
  close_frame = QUICSpec.connection_close_in(client, QUICSpec.datagrams(connection, 1.second))
  close_frame.transport_error_code.should eq code
  connection.closed?.should be_true
end

describe Mica::QUIC::ServerConnection do
  it_satisfies({"QUIC-9001-4.1.2-handshake-done", "QUIC-9000-12.2-coalesced-send", "QUIC-9000-7.3-server-parameters"},
    "completes a handshake with a fake client and sends HANDSHAKE_DONE in a 1-RTT packet") do
    client, connection, driver = QUICSpec.start
    # The block received the server's transport parameters (RFC 9000, section 7.3).
    server_parameters = QUIC::TransportParameters.decode(driver.local_transport_parameters, sent_by: QUIC::Role::Server)
    server_parameters.original_destination_connection_id.should eq client.original_destination_connection_id
    server_parameters.initial_source_connection_id.should eq QUICSpec::LOCAL_CONNECTION_ID
    server_parameters.max_datagram_frame_size.should eq 1_200
    driver.list_of_received_messages.should eq [{Level::Initial, QUICSpec::CLIENT_HELLO}]

    datagrams = QUICSpec.datagrams(connection)
    datagrams.size.should eq 2
    datagrams.first.size.should eq 1_200
    first_packets = client.open_datagram(datagrams.first)
    first_packets.map(&.packet_type).should eq [QUIC::PacketType::Initial, QUIC::PacketType::Handshake]
    initial_frames = frames_of(first_packets, QUIC::PacketType::Initial)
    initial_frames.any? { |frame| frame.is_a?(QUIC::AckFrame) && frame.largest_acknowledged == 0 }.should be_true
    client.open_datagram(datagrams.last).map(&.packet_type).should eq [QUIC::PacketType::Handshake]
    client.list_of_received_crypto_bytes[Level::Initial].size.should eq 94
    client.list_of_received_crypto_bytes[Level::Handshake].size.should eq 1_504
    connection.handshake_complete?.should be_false

    finished = handshake_packet(client, [QUIC::AckFrame.new(1_u64, 0_u64, 1_u64), QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
    connection.receive_datagram(finished, 50.milliseconds)
    connection.handshake_complete?.should be_true
    connection.address_validated?.should be_true
    events = connection.take_list_of_events
    events.size.should eq 1
    events.first.as(QUIC::HandshakeCompleted).alpn_protocol.should eq "h3"
    connection.alpn_protocol.should eq "h3"
    connection.peer_transport_parameters.try(&.initial_max_data).should eq 65_536

    done_datagrams = QUICSpec.datagrams(connection, 60.milliseconds)
    done_datagrams.size.should eq 1
    done_packets = client.open_datagram(done_datagrams.first)
    done_packets.map(&.packet_type).should eq [QUIC::PacketType::OneRtt]
    done_packets.first.list_of_frames.any?(QUIC::HandshakeDoneFrame).should be_true

    # 1-RTT packets are opened and acknowledged; STREAM frames are ignored.
    ping = client.packet(Level::Application, [QUIC::PingFrame.new, QUIC::StreamFrame.new(0_u64, 0_u64, "GET /".to_slice)] of QUIC::Frame)
    connection.receive_datagram(ping, 70.milliseconds)
    ack_packets = client.open_datagram(QUICSpec.datagrams(connection, 75.milliseconds).first)
    ack = frames_of(ack_packets, QUIC::PacketType::OneRtt).compact_map(&.as?(QUIC::AckFrame)).first
    ack.largest_acknowledged.should eq 0
    # 5 ms of delay with the default exponent of 3.
    ack.ack_delay.should eq 5_000 >> 3
    connection.closed?.should be_false
  end

  it_satisfies "QUIC-9001-4.9-key-discard", "discards Initial keys on the first Handshake packet and Handshake keys on completion" do
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    # Only an ACK in Handshake: the client's address is validated and the
    # Initial keys are gone, so a new client Initial is not read.
    connection.receive_datagram(handshake_packet(client, [QUIC::AckFrame.new(1_u64, 0_u64, 1_u64)] of QUIC::Frame), 10.milliseconds)
    connection.address_validated?.should be_true
    client.destination_connection_id = client.original_destination_connection_id
    late_initial = client.initial_datagram([QUIC::PingFrame.new] of QUIC::Frame)
    connection.receive_datagram(late_initial, 20.milliseconds)
    QUICSpec.datagrams(connection, 20.milliseconds).each do |datagram|
      client.open_datagram(datagram).map(&.packet_type).should_not contain(QUIC::PacketType::Initial)
    end
    finished = handshake_packet(client, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
    connection.receive_datagram(finished, 30.milliseconds)
    connection.handshake_complete?.should be_true
    # A Handshake packet after completion is not read: no ACK for it follows.
    connection.receive_datagram(handshake_packet(client, [QUIC::PingFrame.new] of QUIC::Frame), 40.milliseconds)
    QUICSpec.datagrams(connection, 40.milliseconds).each do |datagram|
      client.open_datagram(datagram).map(&.packet_type).should eq [QUIC::PacketType::OneRtt]
    end
  end

  it_satisfies "QUIC-9000-8.1-amplification", "sends at most three times the bytes received until the client's address is validated" do
    client, connection, _ = QUICSpec.start(certificate_bytesize: 8_000)
    datagrams = QUICSpec.datagrams(connection)
    datagrams.sum(&.size).should be <= 3 * 1_200
    datagrams.sum(&.size).should be > 3_000
    # Blocked: no probe timer either (RFC 9002, section 6.2.2.1).
    connection.next_deadline.should eq 10.seconds
    datagrams.each { |datagram| client.open_datagram(datagram) }
    received_so_far = client.list_of_received_crypto_bytes[Level::Handshake].size
    # Another padded Initial (an ACK) raises the allowance by 3,600 bytes.
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    connection.receive_datagram(client.initial_datagram([QUIC::AckFrame.new(0_u64, 0_u64, 0_u64)] of QUIC::Frame), 10.milliseconds)
    more = QUICSpec.datagrams(connection, 10.milliseconds)
    more.sum(&.size).should be <= 3 * 1_200
    more.each { |datagram| client.open_datagram(datagram) }
    # A Handshake packet validates the address and lifts the limit.
    connection.receive_datagram(handshake_packet(client, [QUIC::PingFrame.new] of QUIC::Frame), 20.milliseconds)
    QUICSpec.datagrams(connection, 20.milliseconds).each { |datagram| client.open_datagram(datagram) }
    client.list_of_received_crypto_bytes[Level::Handshake].size.should eq 8_004
    client.list_of_received_crypto_bytes[Level::Handshake].size.should be > received_so_far
  end

  it_satisfies "QUIC-9000-14.1-server-padding", "pads every datagram with an ack-eliciting Initial to 1,200 bytes and keeps datagrams within 1,200" do
    client, connection, _ = QUICSpec.start(certificate_bytesize: 100)
    datagrams = QUICSpec.datagrams(connection)
    datagrams.size.should eq 1
    datagrams.first.size.should eq 1_200
    client.open_datagram(datagrams.first).map(&.packet_type).should eq [QUIC::PacketType::Initial, QUIC::PacketType::Handshake]
    _, big_connection, _ = QUICSpec.start(certificate_bytesize: 2_500)
    QUICSpec.datagrams(big_connection).each(&.size.should(be <= 1_200))
  end

  it_satisfies "QUIC-9000-14.1-initial-datagram-size", "drops a first datagram under 1,200 bytes and any later Initial in one" do
    client = QUICSpec::FakeClient.new
    small = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame, 1_000)
    small.size.should eq 1_000
    expect_raises(QUIC::MalformedPacketError, /under 1200/) do
      QUIC::ServerConnection.new(small, limits: QUIC::ConnectionLimits::PUBLIC_SERVER, now: Time::Span.zero,
        local_connection_id: QUICSpec::LOCAL_CONNECTION_ID, initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new) do |parameters|
        QUICSpec::FakeHandshakeDriver.new(parameters)
      end
    end
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection)
    # A later Initial with a PING in a 600-byte datagram is not acknowledged.
    connection.receive_datagram(client.initial_datagram([QUIC::PingFrame.new] of QUIC::Frame, 600), 10.milliseconds)
    QUICSpec.datagrams(connection, 10.milliseconds).should be_empty
  end

  it_satisfies "QUIC-9000-7.2-short-original-destination", "refuses a first Initial whose Destination Connection ID is under 8 bytes" do
    client = QUICSpec::FakeClient.new
    client.destination_connection_id = Bytes[1, 2, 3, 4, 5, 6, 7]
    datagram = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame)
    expect_raises(QUIC::MalformedPacketError, /under 8 bytes/) do
      QUIC::ServerConnection.new(datagram, limits: QUIC::ConnectionLimits::PUBLIC_SERVER, now: Time::Span.zero,
        local_connection_id: QUICSpec::LOCAL_CONNECTION_ID, initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new) do |parameters|
        QUICSpec::FakeHandshakeDriver.new(parameters)
      end
    end
  end

  it_satisfies "QUIC-9001-5.2-drop-unopenable", "drops a packet that fails to open and goes on" do
    client, connection, driver = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    finished = handshake_packet(client, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
    corrupted = finished.dup
    corrupted[corrupted.size - 3] ^= 0x01_u8
    connection.receive_datagram(corrupted, 10.milliseconds)
    connection.handshake_complete?.should be_false
    connection.closed?.should be_false
    connection.take_list_of_events.should be_empty
    connection.receive_datagram(Bytes[0x40, 1, 2, 3], 11.milliseconds)
    connection.closed?.should be_false
    connection.receive_datagram(handshake_packet(client, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame), 20.milliseconds)
    connection.handshake_complete?.should be_true
    driver.list_of_received_messages.last.should eq({Level::Handshake, QUICSpec::FINISHED})
  end

  it_satisfies "QUIC-9000-7.5-crypto-buffer", "closes with CRYPTO_BUFFER_EXCEEDED when CRYPTO data runs past the reassembly bound" do
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    # Out-of-order data within the bound is held.
    connection.receive_datagram(handshake_packet(client, [QUIC::CryptoFrame.new(8_000_u64, Bytes.new(100))] of QUIC::Frame), 10.milliseconds)
    connection.closed?.should be_false
    flood = handshake_packet(client, [QUIC::CryptoFrame.new(16_300_u64, Bytes.new(200))] of QUIC::Frame)
    connection.receive_datagram(flood, 20.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::CryptoBufferExceeded)
  end

  it "reassembles CRYPTO data that arrives out of order and duplicated" do
    reassembly = QUIC::CryptoStreamReassembly.new(4_096)
    delivered = IO::Memory.new
    reassembly.receive(5_u64, "fghij".to_slice) { |bytes| delivered.write(bytes) }
    reassembly.receive(2_u64, "cde".to_slice) { |bytes| delivered.write(bytes) }
    delivered.size.should eq 0
    reassembly.receive(0_u64, "abc".to_slice) { |bytes| delivered.write(bytes) }
    String.new(delivered.to_slice).should eq "abcdefghij"
    reassembly.receive(0_u64, "abcdefghij".to_slice) { |bytes| delivered.write(bytes) }
    reassembly.receive(8_u64, "ijkl".to_slice) { |bytes| delivered.write(bytes) }
    String.new(delivered.to_slice).should eq "abcdefghijkl"
    reassembly.delivered_offset.should eq 12
    error = expect_raises(QUIC::TransportError) { reassembly.receive(12_u64 + 4_096, Bytes[1]) { } }
    error.error_code.should eq QUIC::TransportErrorCode::CryptoBufferExceeded
  end

  it_satisfies "QUIC-9000-17.2-reserved-bits", "closes with PROTOCOL_VIOLATION when reserved bits are set after unprotecting" do
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    connection.receive_datagram(handshake_packet(client, [QUIC::PingFrame.new] of QUIC::Frame, first_byte_bits: 0x04_u8), 10.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)
  end

  it_satisfies "QUIC-9000-12.4-frame-in-packet-type", "closes with PROTOCOL_VIOLATION for a frame its packet type may not carry" do
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    connection.receive_datagram(handshake_packet(client, [QUIC::StreamFrame.new(0_u64, 0_u64, Bytes[1])] of QUIC::Frame), 10.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)
  end

  it_satisfies "QUIC-9000-19.20-server-only-frames", "closes with PROTOCOL_VIOLATION when a client sends HANDSHAKE_DONE or NEW_TOKEN" do
    [QUIC::HandshakeDoneFrame.new, QUIC::NewTokenFrame.new(Bytes[1])].each do |frame|
      client, connection = QUICSpec.complete_handshake
      connection.take_list_of_events
      connection.receive_datagram(client.packet(Level::Application, [frame] of QUIC::Frame), 200.milliseconds)
      expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)
    end
  end

  it_satisfies "QUIC-9221-3-datagram-negotiated", "closes with PROTOCOL_VIOLATION for a DATAGRAM frame larger than advertised or not negotiated" do
    client, connection = QUICSpec.complete_handshake
    connection.take_list_of_events
    connection.receive_datagram(client.packet(Level::Application, [QUIC::DatagramFrame.new(Bytes.new(100))] of QUIC::Frame), 200.milliseconds)
    connection.closed?.should be_false
    connection.receive_datagram(client.packet(Level::Application, [QUIC::DatagramFrame.new(Bytes.new(1_198))] of QUIC::Frame), 210.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)

    off = QUIC::ConnectionLimits.custom(max_datagram_frame_size: 0)
    client, connection = QUICSpec.complete_handshake(off)
    connection.take_list_of_events
    connection.local_transport_parameters.max_datagram_frame_size.should be_nil
    connection.receive_datagram(client.packet(Level::Application, [QUIC::DatagramFrame.new(Bytes[1])] of QUIC::Frame), 200.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)
  end

  it_satisfies "QUIC-9000-13.1-ack-unsent", "closes with PROTOCOL_VIOLATION for an ACK of a packet never sent" do
    client, connection, _ = QUICSpec.start
    list_of_packets = QUICSpec.datagrams(connection).flat_map { |datagram| client.open_datagram(datagram) }
    # The packet number after the last Handshake packet sent: one past the end.
    unsent_packet_number = list_of_packets.select { |packet| packet.packet_type == QUIC::PacketType::Handshake }.max_of(&.packet_number) + 1
    connection.receive_datagram(handshake_packet(client, [QUIC::AckFrame.new(unsent_packet_number, 0_u64, 0_u64)] of QUIC::Frame), 10.milliseconds)
    expect_closed_with(connection, client, QUIC::TransportErrorCode::ProtocolViolation)
  end

  it_satisfies "QUIC-9001-4.8-crypto-error", "closes with CRYPTO_ERROR 0x0100 plus the alert when the handshake fails" do
    client = QUICSpec::FakeClient.new
    datagram = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame)
    driver = nil
    connection = QUIC::ServerConnection.new(datagram, limits: QUIC::ConnectionLimits::PUBLIC_SERVER, now: Time::Span.zero,
      local_connection_id: QUICSpec::LOCAL_CONNECTION_ID, initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new) do |parameters|
      QUICSpec::FakeHandshakeDriver.new(parameters).tap do |created|
        created.alert_to_fail_with = 120_u8 # no_application_protocol
        driver = created
      end
    end
    event = closed_events(connection).first
    event.error_code.should eq 0x0100 + 120
    event.transport_error_code.try(&.tls_alert).should eq 120
    datagrams = QUICSpec.datagrams(connection)
    close_frame = QUICSpec.connection_close_in(client, datagrams)
    close_frame.error_code.should eq 0x0100 + 120
    close_frame.offending_frame_type.should eq 0x06
    connection.closed?.should be_true
    driver.try(&.wipe_count).should eq 1
    QUICSpec.datagrams(connection).should be_empty
  end

  it_satisfies "QUIC-9000-7.3-client-parameters", "closes with TRANSPORT_PARAMETER_ERROR when the client's initial_source_connection_id does not match" do
    client = QUICSpec::FakeClient.new
    _, connection, _ = QUICSpec.start(client: client, client_hello: client.client_hello(client.transport_parameters(Bytes[9, 9])))
    expect_closed_with(connection, client, QUIC::TransportErrorCode::TransportParameterError)
  end

  it_satisfies "QUIC-9001-5.7-early-one-rtt", "holds 1-RTT packets that arrive before the handshake completes and acknowledges them after" do
    client, connection, _ = QUICSpec.start(QUIC::ConnectionLimits.custom(max_buffered_early_one_rtt_packets: 1))
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    connection.receive_datagram(client.packet(Level::Application, [QUIC::PingFrame.new] of QUIC::Frame), 10.milliseconds)
    # Past the limit of 1: dropped.
    connection.receive_datagram(client.packet(Level::Application, [QUIC::PingFrame.new] of QUIC::Frame), 11.milliseconds)
    QUICSpec.datagrams(connection, 12.milliseconds).should be_empty
    connection.receive_datagram(handshake_packet(client, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame), 20.milliseconds)
    packets = QUICSpec.datagrams(connection, 20.milliseconds).flat_map { |datagram| client.open_datagram(datagram) }
    acks = frames_of(packets, QUIC::PacketType::OneRtt).compact_map(&.as?(QUIC::AckFrame))
    acks.size.should eq 1
    acks.first.largest_acknowledged.should eq 0
    acks.first.first_ack_range.should eq 0
  end

  it_satisfies "QUIC-9000-13.2-ack-generation", "acknowledges every packet number space, coalescing ranges and leaving gaps" do
    client, connection, _ = QUICSpec.start
    QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    client.destination_connection_id = QUICSpec::LOCAL_CONNECTION_ID
    packets = (0...5).map { handshake_packet(client, [QUIC::PingFrame.new] of QUIC::Frame) }
    [0, 1, 3, 4].each { |index| connection.receive_datagram(packets[index], 10.milliseconds) }
    opened = QUICSpec.datagrams(connection, 18.milliseconds).flat_map { |datagram| client.open_datagram(datagram) }
    ack = frames_of(opened, QUIC::PacketType::Handshake).compact_map(&.as?(QUIC::AckFrame)).first
    ranges = [] of {UInt64, UInt64}
    ack.each_acknowledged_range { |smallest, largest| ranges << {smallest, largest} }
    ranges.should eq [{3_u64, 4_u64}, {0_u64, 1_u64}]
    ack.ack_delay.should eq 8_000 >> 3
    # Nothing new: no second ACK.
    QUICSpec.datagrams(connection, 20.milliseconds).should be_empty
    # A duplicate is not processed again but is not an error either.
    connection.receive_datagram(packets[1], 30.milliseconds)
    connection.closed?.should be_false
  end

  it_satisfies "QUIC-9002-6.2-probe-resend", "sends unacknowledged CRYPTO data again after the probe timeout" do
    client, connection, _ = QUICSpec.start
    lost = QUICSpec.datagrams(connection)
    lost.size.should eq 2
    deadline = connection.next_deadline
    deadline.should eq 999.milliseconds
    connection.handle_deadline(999.milliseconds)
    resent = QUICSpec.datagrams(connection, 999.milliseconds)
    resent.size.should eq 2
    resent.each { |datagram| client.open_datagram(datagram) }
    client.list_of_received_crypto_bytes[Level::Initial].size.should eq 94
    client.list_of_received_crypto_bytes[Level::Handshake].size.should eq 1_504
  end

  it_satisfies "QUIC-MICA-handshake-timeout", "closes silently when the handshake does not complete within the handshake timeout" do
    _, connection, driver = QUICSpec.start(QUIC::ConnectionLimits.custom(handshake_timeout: 2.seconds))
    QUICSpec.datagrams(connection)
    connection.handle_deadline(1.second)
    connection.closed?.should be_false
    connection.handle_deadline(2.seconds)
    connection.closed?.should be_true
    event = closed_events(connection).first
    event.transport_error_code.should eq QUIC::TransportErrorCode::NoError
    event.reason_phrase.should eq "handshake timeout"
    QUICSpec.datagrams(connection, 2.seconds).should be_empty
    connection.next_deadline.should be_nil
    driver.wipe_count.should eq 1
  end

  it_satisfies "QUIC-9000-10.1-idle-timeout", "closes silently after the smaller of the two idle timeouts" do
    client, connection = QUICSpec.complete_handshake
    connection.take_list_of_events
    # The client advertised 20 s, the server 30 s.
    connection.receive_datagram(client.packet(Level::Application, [QUIC::PingFrame.new] of QUIC::Frame), 5.seconds)
    connection.handle_deadline(20.seconds)
    connection.closed?.should be_false
    connection.handle_deadline(25.seconds)
    connection.closed?.should be_true
    closed_events(connection).first.reason_phrase.should eq "idle timeout"
  end

  it "reports a CONNECTION_CLOSE from the peer and sends nothing after it" do
    client, connection = QUICSpec.complete_handshake
    connection.take_list_of_events
    close = QUIC::ConnectionCloseFrame.new(0x0101_u64, "bye".to_slice, application_error: true)
    connection.receive_datagram(client.packet(Level::Application, [close] of QUIC::Frame), 200.milliseconds)
    event = closed_events(connection).first
    event.closed_by_peer?.should be_true
    event.application_error?.should be_true
    event.error_code.should eq 0x0101
    event.reason_phrase.should eq "bye"
    QUICSpec.datagrams(connection, 210.milliseconds).should be_empty
  end
end

describe Mica::QUIC::ConnectionLimits do
  it "has presets and checks custom values" do
    QUIC::ConnectionLimits::PUBLIC_SERVER.handshake_timeout.should eq 10.seconds
    QUIC::ConnectionLimits::INTERNAL_SERVER.max_crypto_buffer_bytes.should eq 65_536
    QUIC::ConnectionLimits.custom(max_ack_ranges: 8).max_ack_ranges.should eq 8
    expect_raises(ArgumentError) { QUIC::ConnectionLimits.custom(max_crypto_buffer_bytes: 1_000) }
    expect_raises(ArgumentError) { QUIC::ConnectionLimits.custom(max_udp_payload_size: 1_000) }
    expect_raises(ArgumentError) { QUIC::ConnectionLimits.custom(active_connection_id_limit: 1) }
    QUIC::ConnectionLimits::PUBLIC_SERVER.max_sent_packet_records.should eq 1_024
    QUIC::ConnectionLimits::INTERNAL_SERVER.max_sent_packet_records.should eq 4_096
    expect_raises(ArgumentError) { QUIC::ConnectionLimits.custom(max_sent_packet_records: 3) }
  end
end
