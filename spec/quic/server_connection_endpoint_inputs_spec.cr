require "./support"

private def start_connection(client : QUICSpec::FakeClient, *, local_connection_id : Bytes = QUICSpec::LOCAL_CONNECTION_ID,
                             original_destination_connection_id : Bytes? = nil, retry_source_connection_id : Bytes? = nil,
                             address_validated : Bool = false,
                             endpoint_secrets : QUIC::EndpointSecrets? = nil,
                             client_hello : Bytes = client.client_hello) : {QUIC::ServerConnection, QUICSpec::FakeHandshakeDriver}
  datagram = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client_hello)] of QUIC::Frame)
  driver = nil
  connection = QUIC::ServerConnection.new(datagram, limits: QUIC::ConnectionLimits::PUBLIC_SERVER, now: Time::Span.zero,
    local_connection_id: local_connection_id, initial_keys_provider: QUICSpec::FakeInitialKeysProvider.new,
    original_destination_connection_id: original_destination_connection_id,
    retry_source_connection_id: retry_source_connection_id, address_validated: address_validated,
    endpoint_secrets: endpoint_secrets) do |parameters|
    QUICSpec::FakeHandshakeDriver.new(parameters).tap { |created| driver = created }
  end
  {connection, driver || raise "no driver was built"}
end

describe Mica::QUIC::ServerConnection do
  describe ".new with endpoint inputs" do
    it_satisfies "QUIC-9000-7.3-retry-parameters", "advertises original_destination_connection_id and retry_source_connection_id after a Retry" do
      client = QUICSpec::FakeClient.new
      retry_source_connection_id = Bytes.new(8, 0x72_u8)
      client.destination_connection_id = retry_source_connection_id
      connection, driver = start_connection(client, local_connection_id: retry_source_connection_id,
        original_destination_connection_id: client.original_destination_connection_id,
        retry_source_connection_id: retry_source_connection_id, address_validated: true)
      parameters = QUIC::TransportParameters.decode(driver.local_transport_parameters, sent_by: QUIC::Role::Server)
      parameters.original_destination_connection_id.should eq client.original_destination_connection_id
      parameters.retry_source_connection_id.should eq retry_source_connection_id
      parameters.initial_source_connection_id.should eq retry_source_connection_id
      connection.original_destination_connection_id.should eq client.original_destination_connection_id
      connection.retry_source_connection_id.should eq retry_source_connection_id
      connection.address_validated?.should be_true
      connection.local_transport_parameters.retry_source_connection_id.should eq retry_source_connection_id
    end

    it_satisfies "QUIC-9000-10.3-reset-token-parameter", "advertises the stateless reset token EndpointSecrets gives for its connection ID" do
      secrets = QUICSpec::FakeEndpointSecrets.new
      connection, driver = start_connection(QUICSpec::FakeClient.new, endpoint_secrets: secrets)
      parameters = QUIC::TransportParameters.decode(driver.local_transport_parameters, sent_by: QUIC::Role::Server)
      parameters.stateless_reset_token.should eq secrets.stateless_reset_token(QUICSpec::LOCAL_CONNECTION_ID)
      connection.stateless_reset_token.should eq parameters.stateless_reset_token
      connection.address_validated?.should be_false
    end

    it "refuses Retry inputs that do not match the Initial or each other" do
      client = QUICSpec::FakeClient.new
      expect_raises(ArgumentError) do
        start_connection(client, original_destination_connection_id: client.original_destination_connection_id)
      end
      expect_raises(ArgumentError) do
        start_connection(client, original_destination_connection_id: Bytes.new(8),
          retry_source_connection_id: Bytes.new(8, 0x01_u8))
      end
      # The Initial still carries the client's first Destination Connection ID.
      expect_raises(QUIC::MalformedPacketError) do
        start_connection(client, local_connection_id: Bytes.new(8, 0x72_u8), original_destination_connection_id: Bytes.new(8),
          retry_source_connection_id: Bytes.new(8, 0x72_u8))
      end
    end
  end

  describe "client transport parameters" do
    {
      "stateless_reset_token"              => QUIC::TransportParameters.new(stateless_reset_token: Bytes.new(16)),
      "original_destination_connection_id" => QUIC::TransportParameters.new(original_destination_connection_id: Bytes.new(8)),
      "retry_source_connection_id"         => QUIC::TransportParameters.new(retry_source_connection_id: Bytes.new(8)),
      "preferred_address"                  => QUIC::TransportParameters.new(preferred_address: QUIC::PreferredAddress.new(
        Bytes.new(4), 443_u16, Bytes.new(16), 443_u16, Bytes.new(8), Bytes.new(16))),
    }.each do |parameter_name, server_only_parameters|
      it_satisfies "QUIC-9000-18.2-server-only", "closes with TRANSPORT_PARAMETER_ERROR when a client sends #{parameter_name}" do
        client = QUICSpec::FakeClient.new
        io = IO::Memory.new
        io.write(client.transport_parameters)
        io.write(server_only_parameters.encode)
        connection, _ = start_connection(client, client_hello: client.client_hello(io.to_slice))
        event = connection.take_list_of_events.compact_map(&.as?(QUIC::ConnectionClosed)).first
        event.transport_error_code.should eq QUIC::TransportErrorCode::TransportParameterError
        close_frame = QUICSpec.connection_close_in(client, QUICSpec.datagrams(connection))
        close_frame.frame_type.should eq 0x1c_u64
        close_frame.transport_error_code.should eq QUIC::TransportErrorCode::TransportParameterError
        close_frame.offending_frame_type.should eq 0_u64
      end
    end
  end
end
