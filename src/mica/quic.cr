require "./core"

# The QUIC transport (RFC 9000) in pure Crystal, without I/O: variable-length
# integers, packet headers and packet numbers, every frame of RFC 9000
# section 19 plus DATAGRAM (RFC 9221), transport parameters, and
# `ServerConnection`, a sans-IO server core that takes datagrams and a clock
# and returns datagrams, events and a next deadline.
#
# Mica holds no cryptography. Packet protection and the TLS 1.3 handshake
# arrive through two abstract classes, `PacketProtector` and
# `HandshakeDriver`, which an adapter implements (Amber adapts Beryl's
# `Beryl::QUIC::PacketProtection` and `Beryl::QUIC::ServerHandshake`).
#
# ```
# connection = Mica::QUIC::ServerConnection.new(first_datagram,
#   limits: Mica::QUIC::ConnectionLimits::PUBLIC_SERVER, now: now,
#   local_connection_id: random_connection_id,
#   initial_keys_for: ->(destination_connection_id : Bytes) { initial_keys(destination_connection_id) }) do |local_transport_parameters|
#   handshake_driver_for(local_transport_parameters)
# end
# connection.each_datagram_to_send(now) { |datagram| socket.send(datagram, peer_address) }
# ```
module Mica::QUIC
  # QUIC version 1 (RFC 9000).
  VERSION_1 = 0x0000_0001_u32

  # The smallest datagram a client's Initial may arrive in, and the size a
  # server pads every datagram that carries an Initial packet to (RFC 9000,
  # section 14.1).
  MINIMUM_INITIAL_DATAGRAM_BYTESIZE = 1_200

  # The longest connection ID QUIC version 1 allows (RFC 9000, section 17.2).
  MAXIMUM_CONNECTION_ID_BYTESIZE = 20

  # The shortest Destination Connection ID a client's first Initial may
  # carry (RFC 9000, section 7.2).
  MINIMUM_ORIGINAL_DESTINATION_CONNECTION_ID_BYTESIZE = 8

  # The largest value a variable-length integer can hold (2^62 - 1).
  MAXIMUM_VARIABLE_LENGTH_INTEGER = (1_u64 << 62) - 1

  # The largest stream count MAX_STREAMS, STREAMS_BLOCKED and the
  # initial_max_streams transport parameters may carry (2^60).
  MAXIMUM_STREAM_COUNT = 1_u64 << 60

  # The bytes of a stateless reset token (RFC 9000, section 10.3) and of a
  # Retry Integrity Tag (RFC 9001, section 5.8).
  STATELESS_RESET_TOKEN_BYTESIZE = 16
  RETRY_INTEGRITY_TAG_BYTESIZE   = 16

  # The bytes of a packet that header protection samples (RFC 9001,
  # section 5.4.2), the same for every AEAD QUIC version 1 uses.
  HEADER_PROTECTION_SAMPLE_BYTESIZE = 16
end

require "./quic/transport_error_code"
require "./quic/errors"
require "./quic/role"
require "./quic/payload_reader"
require "./quic/variable_length_integer"
require "./quic/packet_type"
require "./quic/packet_header"
require "./quic/packet_number"
require "./quic/frame"
require "./quic/frame_parser"
require "./quic/transport_parameters"
require "./quic/crypto_boundary"
require "./quic/peer_address"
require "./quic/address_validation_token"
require "./quic/endpoint_packet_builder"
require "./quic/connection_limits"
require "./quic/event"
require "./quic/crypto_stream_reassembly"
require "./quic/packet_number_space"
require "./quic/round_trip_time_estimator"
require "./quic/sent_packet"
require "./quic/pacer"
require "./quic/congestion_controller"
require "./quic/new_reno_congestion_controller"
require "./quic/ecn_validation_outcome"
require "./quic/acknowledgment_result"
require "./quic/expired_loss_detection_timer"
require "./quic/loss_detection"
require "./quic/server_connection"
require "./quic/retry_policy"
require "./quic/endpoint_limits"
require "./quic/new_connection_request"
require "./quic/server_endpoint"
