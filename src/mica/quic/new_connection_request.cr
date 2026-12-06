module Mica::QUIC
  # What a `ServerEndpoint` hands its connection factory when a client
  # Initial starts a new connection: the datagram, where it came from, the
  # connection ID the endpoint chose and routes, and what address
  # validation established (RFC 9000, sections 7.3 and 8.1).
  #
  # ```
  # endpoint = Mica::QUIC::ServerEndpoint.new(endpoint_secrets: secrets, initial_keys_provider: provider) do |request|
  #   request.start_server_connection(limits: Mica::QUIC::ConnectionLimits::PUBLIC_SERVER,
  #     initial_keys_provider: provider) { |local_transport_parameters| driver_for(local_transport_parameters) }
  # end
  # ```
  struct NewConnectionRequest
    getter first_datagram : Bytes
    getter peer_address : PeerAddress
    getter now : Time::Span
    getter local_connection_id : Bytes
    # Set after a Retry: the Destination Connection ID of the Initial that
    # preceded it.
    getter original_destination_connection_id : Bytes?
    # Set after a Retry: the Retry's Source Connection ID, which equals
    # `local_connection_id`.
    getter retry_source_connection_id : Bytes?
    # True when a Retry or NEW_TOKEN token proved the client's address.
    getter? address_validated : Bool
    getter endpoint_secrets : EndpointSecrets

    def initialize(*, @first_datagram : Bytes, @peer_address : PeerAddress, @now : Time::Span,
                   @local_connection_id : Bytes, @original_destination_connection_id : Bytes?,
                   @retry_source_connection_id : Bytes?, @address_validated : Bool,
                   @endpoint_secrets : EndpointSecrets)
    end

    # Returns a `ServerConnection` started from this request, passing every
    # value the endpoint established; the block returns the
    # `HandshakeDriver` as for `ServerConnection.new`.
    def start_server_connection(*, limits : ConnectionLimits, initial_keys_provider : InitialKeysProvider,
                                congestion_controller : CongestionController = NewRenoCongestionController.new,
                                & : Bytes -> HandshakeDriver) : ServerConnection
      ServerConnection.new(@first_datagram, limits: limits, now: @now, local_connection_id: @local_connection_id,
        initial_keys_provider: initial_keys_provider, congestion_controller: congestion_controller,
        original_destination_connection_id: @original_destination_connection_id,
        retry_source_connection_id: @retry_source_connection_id, address_validated: @address_validated,
        endpoint_secrets: @endpoint_secrets) { |local_transport_parameters| yield local_transport_parameters }
    end
  end
end
