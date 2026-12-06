module Mica::QUIC
  # The bounds a `ServerEndpoint` keeps on its own state: how many
  # connections it routes to, and how many connectionless packets (Version
  # Negotiation, Retry, stateless reset, INVALID_TOKEN close) wait to be
  # sent. Use a preset or `EndpointLimits.custom`.
  #
  # ```
  # limits = Mica::QUIC::EndpointLimits.custom(max_connections: 1_000)
  # limits.max_queued_endpoint_datagrams # => 256 (from PUBLIC_SERVER)
  # ```
  struct EndpointLimits
    # Connections routed at once. A client Initial that would start one
    # more is dropped.
    getter max_connections : Int32
    # Connectionless datagrams waiting to be sent; past it new ones are
    # dropped (the packets they answer can be resent by their senders).
    getter max_queued_endpoint_datagrams : Int32
    # Connectionless datagrams one `ServerEndpoint#each_datagram_to_send`
    # call yields, so one call never runs unbounded.
    getter max_endpoint_datagrams_per_send_call : Int32

    def initialize(*, @max_connections : Int32, @max_queued_endpoint_datagrams : Int32,
                   @max_endpoint_datagrams_per_send_call : Int32)
      raise ArgumentError.new("max_connections must be positive") if @max_connections < 1
      raise ArgumentError.new("max_queued_endpoint_datagrams must be positive") if @max_queued_endpoint_datagrams < 1
      raise ArgumentError.new("max_endpoint_datagrams_per_send_call must be positive") if @max_endpoint_datagrams_per_send_call < 1
    end

    # Returns limits that start from `PUBLIC_SERVER` and change only the
    # values given.
    def self.custom(*, max_connections : Int32 = PUBLIC_SERVER.max_connections,
                    max_queued_endpoint_datagrams : Int32 = PUBLIC_SERVER.max_queued_endpoint_datagrams,
                    max_endpoint_datagrams_per_send_call : Int32 = PUBLIC_SERVER.max_endpoint_datagrams_per_send_call) : self
      new(max_connections: max_connections, max_queued_endpoint_datagrams: max_queued_endpoint_datagrams,
        max_endpoint_datagrams_per_send_call: max_endpoint_datagrams_per_send_call)
    end

    # For a server that faces the internet: 10,000 connections, 256 queued
    # connectionless datagrams, 64 per send call.
    PUBLIC_SERVER = new(max_connections: 10_000, max_queued_endpoint_datagrams: 256,
      max_endpoint_datagrams_per_send_call: 64)

    # For a server behind a proxy the operator runs: 100,000 connections,
    # 1,024 queued connectionless datagrams, 256 per send call.
    INTERNAL_SERVER = new(max_connections: 100_000, max_queued_endpoint_datagrams: 1_024,
      max_endpoint_datagrams_per_send_call: 256)
  end
end
