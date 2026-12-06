require "./support"

private alias Level = QUIC::EncryptionLevel

private CLIENT_ADDRESS = QUIC::PeerAddress.new(Bytes[192, 0, 2, 1], 50_000_u16)
private OTHER_ADDRESS  = QUIC::PeerAddress.new(Bytes[198, 51, 100, 7], 50_000_u16)
private WALL_CLOCK     = Time.utc(2026, 12, 6, 12, 0, 0)

# An endpoint over the spec's fake crypto, with the drivers its factory
# built.
private class EndpointUnderTest
  getter secrets = QUICSpec::FakeEndpointSecrets.new
  getter initial_keys_provider = QUICSpec::FakeInitialKeysProvider.new
  getter list_of_drivers = [] of QUICSpec::FakeHandshakeDriver
  getter list_of_requests = [] of QUIC::NewConnectionRequest
  getter endpoint : QUIC::ServerEndpoint

  def initialize(retry_policy : QUIC::RetryPolicy = QUIC::RetryPolicy.never,
                 limits : QUIC::EndpointLimits = QUIC::EndpointLimits::PUBLIC_SERVER)
    secrets = @secrets
    provider = @initial_keys_provider
    list_of_drivers = @list_of_drivers
    list_of_requests = @list_of_requests
    @endpoint = QUIC::ServerEndpoint.new(endpoint_secrets: secrets, initial_keys_provider: provider,
      retry_policy: retry_policy, limits: limits, random: Random.new(2026)) do |request|
      list_of_requests << request
      request.start_server_connection(limits: QUIC::ConnectionLimits::PUBLIC_SERVER, initial_keys_provider: provider) do |parameters|
        QUICSpec::FakeHandshakeDriver.new(parameters).tap { |driver| list_of_drivers << driver }
      end
    end
  end

  def endpoint_datagrams : Array({Bytes, QUIC::PeerAddress})
    list = [] of {Bytes, QUIC::PeerAddress}
    @endpoint.each_datagram_to_send(Time::Span.zero) { |datagram, peer_address| list << {datagram.dup, peer_address} }
    list
  end
end

private def first_initial(client : QUICSpec::FakeClient) : Bytes
  client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame)
end

private def server_parameters(driver : QUICSpec::FakeHandshakeDriver) : QUIC::TransportParameters
  QUIC::TransportParameters.decode(driver.local_transport_parameters, sent_by: QUIC::Role::Server)
end

# Sends a first Initial to an endpoint that always asks for a Retry and
# returns the Retry's header.
private def retry_header_for(under_test : EndpointUnderTest, client : QUICSpec::FakeClient) : QUIC::PacketHeader
  under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK).should be_nil
  datagrams = under_test.endpoint_datagrams
  datagrams.size.should eq 1
  QUIC::PacketHeader.parse(datagrams.first[0], short_header_connection_id_bytesize: 8).header
end

# Follows a Retry the way a client does (RFC 9000, section 17.2.5.2).
private def follow_retry(client : QUICSpec::FakeClient, retry_header : QUIC::PacketHeader) : Nil
  client.destination_connection_id = retry_header.source_connection_id
  client.initial_token = retry_header.token
end

private def expect_invalid_token_close(under_test : EndpointUnderTest, client : QUICSpec::FakeClient) : Nil
  under_test.endpoint.connection_count.should eq 0
  datagrams = under_test.endpoint_datagrams
  datagrams.size.should eq 1
  datagram, peer_address = datagrams.first
  peer_address.should eq CLIENT_ADDRESS
  datagram.size.should eq QUIC::MINIMUM_INITIAL_DATAGRAM_BYTESIZE
  opened = client.open_datagram(datagram)
  opened.map(&.packet_type).should eq [QUIC::PacketType::Initial]
  close_frame = opened.first.list_of_frames.compact_map(&.as?(QUIC::ConnectionCloseFrame)).first
  close_frame.frame_type.should eq 0x1c_u64
  close_frame.transport_error_code.should eq QUIC::TransportErrorCode::InvalidToken
  close_frame.offending_frame_type.should eq 0_u64
end

private def short_header_datagram(destination_connection_id : Bytes, bytesize : Int32) : Bytes
  datagram = Bytes.new(bytesize, 0x33_u8)
  datagram[0] = 0x41_u8
  datagram[1, destination_connection_id.size].copy_from(destination_connection_id)
  datagram
end

private def unsupported_version_datagram(bytesize : Int32, version : UInt32 = 0x1a2a_3a4a_u32) : Bytes
  io = IO::Memory.new
  io.write_byte(0xc0_u8)
  io.write_bytes(version, IO::ByteFormat::BigEndian)
  io.write_byte(9_u8)
  io.write(Bytes.new(9, 0xdd_u8))
  io.write_byte(4_u8)
  io.write(Bytes[0xa1, 0xa2, 0xa3, 0xa4])
  while io.size < bytesize
    io.write_byte(0_u8)
  end
  io.to_slice
end

describe Mica::QUIC::ServerEndpoint do
  describe "Version Negotiation" do
    it_satisfies "QUIC-9000-6.1-version-negotiation", "answers an unknown version in a 1,200-byte datagram with Version Negotiation and no connection" do
      under_test = EndpointUnderTest.new
      under_test.endpoint.receive_datagram(unsupported_version_datagram(1_200), CLIENT_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should be_nil
      under_test.endpoint.connection_count.should eq 0
      datagrams = under_test.endpoint_datagrams
      datagrams.size.should eq 1
      datagram, peer_address = datagrams.first
      peer_address.should eq CLIENT_ADDRESS
      header = QUIC::PacketHeader.parse(datagram, short_header_connection_id_bytesize: 8).header
      header.packet_type.version_negotiation?.should be_true
      header.destination_connection_id.should eq Bytes[0xa1, 0xa2, 0xa3, 0xa4]
      header.source_connection_id.should eq Bytes.new(9, 0xdd_u8)
      header.list_of_supported_versions.first.should eq QUIC::VERSION_1
      (header.list_of_supported_versions.last & 0x0f0f_0f0f_u32).should eq 0x0a0a_0a0a_u32
    end

    it_satisfies "QUIC-9000-5.2.2-version-negotiation-size", "drops an unknown version in a datagram under 1,200 bytes, and never answers Version Negotiation" do
      under_test = EndpointUnderTest.new
      under_test.endpoint.receive_datagram(unsupported_version_datagram(1_199), CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK)
      under_test.endpoint.receive_datagram(unsupported_version_datagram(1_200, version: 0_u32), CLIENT_ADDRESS,
        Time::Span.zero, WALL_CLOCK)
      under_test.endpoint_datagrams.should be_empty
      under_test.endpoint.connection_count.should eq 0
    end
  end

  describe "routing" do
    it_satisfies({"QUIC-9000-7.2-original-destination-routing", "QUIC-9000-10.3-reset-token-parameter"},
      "starts one connection for a first Initial, routes a resent first Initial to it, and carries the reset token") do
      under_test = EndpointUnderTest.new
      client = QUICSpec::FakeClient.new
      first = first_initial(client)
      connection = under_test.endpoint.receive_datagram(first, CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK).should_not be_nil
      under_test.endpoint.connection_count.should eq 1
      under_test.endpoint.peer_address_for(connection).should eq CLIENT_ADDRESS
      under_test.endpoint.connection_for(client.original_destination_connection_id).should be connection
      under_test.endpoint.connection_for(connection.local_connection_id).should be connection
      connection.local_connection_id.size.should eq 8
      connection.address_validated?.should be_false
      parameters = server_parameters(under_test.list_of_drivers.first)
      parameters.stateless_reset_token.should eq under_test.secrets.stateless_reset_token(connection.local_connection_id)
      parameters.original_destination_connection_id.should eq client.original_destination_connection_id
      parameters.retry_source_connection_id.should be_nil

      # The client resends its first Initial (its first one was lost).
      resent = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame)
      under_test.endpoint.receive_datagram(resent, CLIENT_ADDRESS, 10.milliseconds, WALL_CLOCK).should be connection
      under_test.endpoint.connection_count.should eq 1
      under_test.list_of_drivers.size.should eq 1
    end

    it_satisfies "QUIC-9000-7.2-original-destination-routing", "stops routing the original Destination Connection ID once the handshake completes" do
      under_test = EndpointUnderTest.new
      client = QUICSpec::FakeClient.new
      connection = under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should_not be_nil
      QUICSpec.datagrams(connection).each { |datagram| client.open_datagram(datagram) }
      client.destination_connection_id = connection.local_connection_id
      finished = client.packet(Level::Handshake, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
      under_test.endpoint.receive_datagram(finished, CLIENT_ADDRESS, 50.milliseconds, WALL_CLOCK).should be connection
      connection.handshake_complete?.should be_true
      under_test.endpoint.connection_for(client.original_destination_connection_id).should be_nil
      under_test.endpoint.connection_for(connection.local_connection_id).should be connection
    end

    it "routes 1-RTT packets by the local connection ID and registered ones, and forgets every route of a closed connection" do
      under_test = EndpointUnderTest.new
      client = QUICSpec::FakeClient.new
      connection = under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should_not be_nil
      extra_connection_id = Bytes.new(8, 0x42_u8)
      under_test.endpoint.register_connection_id(extra_connection_id, connection)
      under_test.endpoint.receive_datagram(short_header_datagram(extra_connection_id, 60), CLIENT_ADDRESS,
        1.millisecond, WALL_CLOCK).should be connection
      under_test.endpoint.receive_datagram(short_header_datagram(connection.local_connection_id, 60), CLIENT_ADDRESS,
        1.millisecond, WALL_CLOCK).should be connection
      under_test.endpoint_datagrams.should be_empty

      under_test.endpoint.retire_connection_id(extra_connection_id)
      under_test.endpoint.connection_for(extra_connection_id).should be_nil
      expect_raises(ArgumentError) { under_test.endpoint.register_connection_id(Bytes.new(5), connection) }

      connection.handle_deadline(1.minute)
      connection.closed?.should be_true
      under_test.endpoint.forget_closed_connections.should eq [connection]
      under_test.endpoint.connection_count.should eq 0
      under_test.endpoint.connection_for(connection.local_connection_id).should be_nil
      under_test.endpoint.connection_for(client.original_destination_connection_id).should be_nil
    end

    it_satisfies "QUIC-9000-14.1-endpoint-initial-size", "starts no connection for an Initial under 1,200 bytes or with a Destination Connection ID under 8 bytes" do
      under_test = EndpointUnderTest.new
      client = QUICSpec::FakeClient.new
      small = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client.client_hello)] of QUIC::Frame, 1_199)
      under_test.endpoint.receive_datagram(small, CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK).should be_nil
      client.destination_connection_id = Bytes[1, 2, 3, 4, 5, 6, 7]
      under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK).should be_nil
      under_test.endpoint.connection_count.should eq 0
      under_test.endpoint_datagrams.should be_empty
    end

    it "drops a client Initial past max_connections" do
      under_test = EndpointUnderTest.new(limits: QUIC::EndpointLimits.custom(max_connections: 1))
      under_test.endpoint.receive_datagram(first_initial(QUICSpec::FakeClient.new), CLIENT_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should_not be_nil
      second_client = QUICSpec::FakeClient.new
      second_client.destination_connection_id = Bytes.new(8, 0x99_u8)
      under_test.endpoint.receive_datagram(first_initial(second_client), OTHER_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should be_nil
      under_test.endpoint.connection_count.should eq 1
    end
  end

  describe "Retry" do
    it_satisfies({"QUIC-9000-8.1.2-retry", "QUIC-9000-7.3-retry-parameters"},
      "sends a Retry and no connection, then starts exactly one validated connection for the Initial that carries its token") do
      under_test = EndpointUnderTest.new(retry_policy: QUIC::RetryPolicy.always)
      client = QUICSpec::FakeClient.new
      retry_header = retry_header_for(under_test, client)
      retry_header.packet_type.retry?.should be_true
      retry_header.destination_connection_id.should eq client.source_connection_id
      retry_header.source_connection_id.size.should eq 8
      under_test.endpoint.connection_count.should eq 0
      under_test.list_of_drivers.should be_empty
      # The Retry Integrity Tag covers the original Destination Connection ID.
      under_test.secrets.list_of_retry_integrity_inputs.first[0].should eq client.original_destination_connection_id

      follow_retry(client, retry_header)
      second_initial = first_initial(client)
      connection = under_test.endpoint.receive_datagram(second_initial, CLIENT_ADDRESS, 30.milliseconds,
        WALL_CLOCK + 1.second).should_not be_nil
      under_test.endpoint.connection_count.should eq 1
      connection.address_validated?.should be_true
      connection.local_connection_id.should eq retry_header.source_connection_id
      parameters = server_parameters(under_test.list_of_drivers.first)
      parameters.original_destination_connection_id.should eq client.original_destination_connection_id
      parameters.retry_source_connection_id.should eq retry_header.source_connection_id
      parameters.initial_source_connection_id.should eq retry_header.source_connection_id
      # Initial keys come from the Destination Connection ID of the new Initial.
      under_test.initial_keys_provider.list_of_requested_connection_ids.last.should eq retry_header.source_connection_id

      # A resent second Initial goes to the same connection.
      resent = first_initial(client)
      under_test.endpoint.receive_datagram(resent, CLIENT_ADDRESS, 40.milliseconds, WALL_CLOCK + 1.second).should be connection
      under_test.endpoint.connection_count.should eq 1
      under_test.list_of_drivers.size.should eq 1
      under_test.endpoint_datagrams.should be_empty
      # The validated address lifts the 3x limit: the server's first flight
      # goes out whole.
      QUICSpec.datagrams(connection, 30.milliseconds).sum(&.size).should be > 0
    end

    it_satisfies "QUIC-9000-8.1.2-retry", "asks the policy's predicate with the client's address and the clock" do
      list_of_questions = [] of {QUIC::PeerAddress, Time::Span}
      policy = QUIC::RetryPolicy.decided_by do |peer_address, now|
        list_of_questions << {peer_address, now}
        peer_address == OTHER_ADDRESS
      end
      under_test = EndpointUnderTest.new(retry_policy: policy)
      under_test.endpoint.receive_datagram(first_initial(QUICSpec::FakeClient.new), CLIENT_ADDRESS, 5.milliseconds,
        WALL_CLOCK).should_not be_nil
      other_client = QUICSpec::FakeClient.new
      other_client.destination_connection_id = Bytes.new(8, 0x31_u8)
      under_test.endpoint.receive_datagram(first_initial(other_client), OTHER_ADDRESS, 6.milliseconds,
        WALL_CLOCK).should be_nil
      list_of_questions.should eq [{CLIENT_ADDRESS, 5.milliseconds}, {OTHER_ADDRESS, 6.milliseconds}]
      under_test.endpoint_datagrams.map { |entry| QUIC::PacketHeader.parse(entry[0], short_header_connection_id_bytesize: 8).header.packet_type }
        .should eq [QUIC::PacketType::Retry]
      QUIC::RetryPolicy.never.requires_address_validation?(CLIENT_ADDRESS, Time::Span.zero).should be_false
    end

    it_satisfies "QUIC-9000-8.1.2-invalid-token", "closes with INVALID_TOKEN, and starts no connection, for an expired Retry token" do
      under_test = EndpointUnderTest.new(retry_policy: QUIC::RetryPolicy.always)
      client = QUICSpec::FakeClient.new
      follow_retry(client, retry_header_for(under_test, client))
      under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, 1.second,
        WALL_CLOCK + 10.seconds + 1.millisecond).should be_nil
      expect_invalid_token_close(under_test, client)
    end

    it_satisfies "QUIC-9000-8.1.2-invalid-token", "closes with INVALID_TOKEN for a Retry token from another address or another Destination Connection ID" do
      under_test = EndpointUnderTest.new(retry_policy: QUIC::RetryPolicy.always)
      client = QUICSpec::FakeClient.new
      retry_header = retry_header_for(under_test, client)
      follow_retry(client, retry_header)
      under_test.endpoint.receive_datagram(first_initial(client), OTHER_ADDRESS, 1.second, WALL_CLOCK).should be_nil
      under_test.endpoint.connection_count.should eq 0
      datagrams = under_test.endpoint_datagrams
      datagrams.size.should eq 1
      datagrams.first[1].should eq OTHER_ADDRESS
      client.open_datagram(datagrams.first[0]).first.list_of_frames.compact_map(&.as?(QUIC::ConnectionCloseFrame))
        .first.transport_error_code.should eq QUIC::TransportErrorCode::InvalidToken

      # The same token to a Destination Connection ID the Retry did not name.
      client.destination_connection_id = Bytes.new(8, 0x64_u8)
      under_test.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, 1.second, WALL_CLOCK).should be_nil
      expect_invalid_token_close(under_test, client)
    end

    it_satisfies "QUIC-9000-8.1.3-token-validation", "ignores a token it cannot open: a Retry when the policy asks, a connection when it does not" do
      client = QUICSpec::FakeClient.new
      client.initial_token = Bytes.new(40, 0x6b_u8)
      asking = EndpointUnderTest.new(retry_policy: QUIC::RetryPolicy.always)
      asking.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero, WALL_CLOCK).should be_nil
      asking.endpoint_datagrams.map { |entry| QUIC::PacketHeader.parse(entry[0], short_header_connection_id_bytesize: 8).header.packet_type }
        .should eq [QUIC::PacketType::Retry]

      not_asking = EndpointUnderTest.new
      connection = not_asking.endpoint.receive_datagram(first_initial(client), CLIENT_ADDRESS, Time::Span.zero,
        WALL_CLOCK).should_not be_nil
      connection.address_validated?.should be_false
    end

    it_satisfies "QUIC-9000-8.1.3-token-validation", "takes a valid NEW_TOKEN token as a validated address, and ignores one from another address" do
      under_test = EndpointUnderTest.new(retry_policy: QUIC::RetryPolicy.always)
      new_token = QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: CLIENT_ADDRESS.ip_address_bytes,
        issued_at: WALL_CLOCK - 1.hour)
      client = QUICSpec::FakeClient.new
      client.initial_token = under_test.secrets.seal_token(new_token.encode)
      # A different port is the same client behind a rebinding NAT.
      rebound_address = QUIC::PeerAddress.new(CLIENT_ADDRESS.ip_address_bytes, 61_000_u16)
      connection = under_test.endpoint.receive_datagram(first_initial(client), rebound_address, Time::Span.zero,
        WALL_CLOCK).should_not be_nil
      connection.address_validated?.should be_true
      server_parameters(under_test.list_of_drivers.first).retry_source_connection_id.should be_nil
      under_test.endpoint_datagrams.should be_empty

      other_client = QUICSpec::FakeClient.new
      other_client.destination_connection_id = Bytes.new(8, 0x52_u8)
      other_client.initial_token = client.initial_token
      under_test.endpoint.receive_datagram(first_initial(other_client), OTHER_ADDRESS, Time::Span.zero, WALL_CLOCK).should be_nil
      under_test.endpoint_datagrams.map { |entry| QUIC::PacketHeader.parse(entry[0], short_header_connection_id_bytesize: 8).header.packet_type }
        .should eq [QUIC::PacketType::Retry]
    end
  end

  describe "stateless reset" do
    it_satisfies({"QUIC-9000-10.3-stateless-reset", "QUIC-9000-10.3.3-reset-size"},
      "answers a 1-RTT packet for an unknown connection ID with a smaller reset carrying that ID's token") do
      under_test = EndpointUnderTest.new
      unknown_connection_id = Bytes.new(8, 0x7e_u8)
      under_test.endpoint.receive_datagram(short_header_datagram(unknown_connection_id, 100), CLIENT_ADDRESS,
        Time::Span.zero, WALL_CLOCK).should be_nil
      under_test.endpoint.receive_datagram(short_header_datagram(unknown_connection_id, 30), CLIENT_ADDRESS,
        Time::Span.zero, WALL_CLOCK).should be_nil
      datagrams = under_test.endpoint_datagrams
      datagrams.map(&.[0].size).should eq [43, 29]
      datagrams.each do |datagram, peer_address|
        peer_address.should eq CLIENT_ADDRESS
        (datagram[0] & 0xc0_u8).should eq 0x40_u8
        datagram[datagram.size - 16, 16].should eq under_test.secrets.stateless_reset_token(unknown_connection_id)
      end
    end

    it_satisfies "QUIC-9000-10.3.3-reset-size", "sends no reset for a packet of 21 bytes or less, so two endpoints cannot loop" do
      under_test = EndpointUnderTest.new
      unknown_connection_id = Bytes.new(8, 0x7e_u8)
      [9, 21].each do |bytesize|
        under_test.endpoint.receive_datagram(short_header_datagram(unknown_connection_id, bytesize), CLIENT_ADDRESS,
          Time::Span.zero, WALL_CLOCK)
      end
      under_test.endpoint_datagrams.should be_empty
      # A reset answering a reset shrinks by at least a byte each time.
      bytesize = 30
      while reset = QUIC::EndpointPacketBuilder.stateless_reset_packet(triggering_packet_bytesize: bytesize,
              stateless_reset_token: Bytes.new(16), random: Random.new(bytesize))
        reset.size.should be < bytesize
        bytesize = reset.size
      end
      bytesize.should eq 21
    end
  end

  describe "#each_datagram_to_send" do
    it "yields at most max_endpoint_datagrams_per_send_call per call and queues at most max_queued_endpoint_datagrams" do
      limits = QUIC::EndpointLimits.custom(max_queued_endpoint_datagrams: 5, max_endpoint_datagrams_per_send_call: 2)
      under_test = EndpointUnderTest.new(limits: limits)
      8.times do |index|
        under_test.endpoint.receive_datagram(short_header_datagram(Bytes.new(8, index.to_u8), 50), CLIENT_ADDRESS,
          Time::Span.zero, WALL_CLOCK)
      end
      under_test.endpoint_datagrams.size.should eq 2
      under_test.endpoint_datagrams.size.should eq 2
      under_test.endpoint.has_endpoint_datagrams_to_send?.should be_true
      under_test.endpoint_datagrams.size.should eq 1
      under_test.endpoint.has_endpoint_datagrams_to_send?.should be_false
    end
  end

  it "refuses connection IDs shorter than 8 bytes" do
    expect_raises(ArgumentError) do
      QUIC::ServerEndpoint.new(endpoint_secrets: QUICSpec::FakeEndpointSecrets.new,
        initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new, local_connection_id_bytesize: 4) do |request|
        raise "no connection is started"
      end
    end
  end
end
