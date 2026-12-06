# QUIC transport and the server connection core

`Mica::QUIC` is the transport half of QUIC version 1 (RFC 9000) in pure
Crystal with no I/O: the packet and frame codec, transport parameters, and
`ServerConnection`, a sans-IO server core that runs the handshake to a 1-RTT
connection. Mica holds no cryptography. Packet protection and the TLS 1.3
handshake arrive through three abstract classes, which Amber adapts from
Beryl (`Beryl::QUIC::PacketProtection` and `Beryl::QUIC::ServerHandshake`).
Amber owns the UDP socket, timers and scheduling.

```crystal
require "mica/quic"
```

## Codec

- `VariableLengthInteger` encodes and decodes the integers of RFC 9000,
  section 16.
- `PacketHeader.parse_list_of_coalesced_packets(datagram, short_header_connection_id_bytesize:)`
  splits a datagram into `ParsedPacket`s: each packet's header, the offset of
  its packet number (where header protection removal starts) and its length.
  Long headers (Initial with its token, 0-RTT, Handshake, Retry), Version
  Negotiation and 1-RTT short headers (spin and key phase bits) parse and
  serialize. A packet that cannot be read raises `MalformedPacketError` from
  `PacketHeader.parse`, and is dropped by the coalesced parser.
- `PacketNumber.bytesize_to_send` and `PacketNumber.decode` follow RFC 9000
  Appendix A.2 and A.3.
- Every frame of RFC 9000, section 19, and DATAGRAM (RFC 9221) is a struct
  that serializes with `to_slice` or `write(io)`; `FrameParser.parse_list_of_frames(payload, packet_type)`
  reads them back to equal frames. A frame in a packet type Table 3 does not
  allow raises `TransportError` with PROTOCOL_VIOLATION; a frame cut short,
  of an unknown type, or with a value its section forbids raises
  FRAME_ENCODING_ERROR.
- `TransportParameters#encode` and `TransportParameters.decode(bytes, sent_by:)`
  apply section 18's rules: duplicates, server-only parameters from a client,
  out-of-range values and a missing initial_source_connection_id raise
  TRANSPORT_PARAMETER_ERROR; unknown ids are ignored.

`TransportError` carries the `TransportErrorCode` (RFC 9000, section 20.1)
and the type of the frame that broke the rule, ready for CONNECTION_CLOSE.

## The crypto boundary

```crystal
class MyProtector < Mica::QUIC::PacketProtector
  def tag_bytesize : Int32; end
  def seal(packet_number : UInt64, header : Bytes, plaintext : Bytes) : Bytes; end          # ciphertext ++ tag
  def open(packet_number : UInt64, header : Bytes, ciphertext_and_tag : Bytes) : Bytes?; end # nil when the tag fails
  def header_protection_mask(sample : Bytes) : Bytes; end                                  # 5 bytes
  def header_protection_mask(sample : Bytes, into mask : Bytes) : Nil; end
end
```

`InitialKeysProvider#initial_keys_for(client_destination_connection_id)`
returns the Initial `InstalledKeys`. `HandshakeDriver` takes CRYPTO data per
`EncryptionLevel`, returns CRYPTO data to send and newly installed keys,
reports `complete?`, the client's encoded transport parameters and the ALPN
protocol, raises `HandshakeFailure` with the TLS alert, and erases its
secrets in `wipe`.

## The server connection

```crystal
connection = Mica::QUIC::ServerConnection.new(first_datagram,
  limits: Mica::QUIC::ConnectionLimits::PUBLIC_SERVER, now: now,
  local_connection_id: random_connection_id, initial_keys_provider: provider) do |local_transport_parameters|
  BerylHandshakeDriver.new(tls_context, local_transport_parameters)
end
connection.each_datagram_to_send(now) { |datagram| socket.send(datagram, peer_address) }
connection.receive_datagram(bytes, now)
connection.take_list_of_events # HandshakeCompleted, ConnectionClosed
connection.next_deadline       # Time::Span?, for the caller's timer
connection.handle_deadline(now)
```

- The first datagram must be at least 1,200 bytes and hold a version 1
  Initial with a Destination Connection ID of at least 8 bytes; otherwise the
  constructor raises `MalformedPacketError` and the caller drops it.
- Packets are unprotected, opened and checked in order; a packet that fails
  to open is dropped silently; reserved bits set after unprotecting close the
  connection with PROTOCOL_VIOLATION.
- CRYPTO data is reassembled per level up to `max_crypto_buffer_bytes`
  ahead (CRYPTO_BUFFER_EXCEEDED past it) and fed to the driver.
- Every packet number space is acknowledged with its ranges and ACK Delay.
  Datagrams hold at most 1,200 bytes; one that carries an ack-eliciting
  Initial is padded to 1,200. Until a Handshake packet from the client
  validates its address, the server sends at most three times what it
  received, and arms no probe timer while that blocks it.
- Initial keys go when the first Handshake packet opens; Handshake keys go
  when the handshake completes, which confirms it on a server, and
  HANDSHAKE_DONE follows in a 1-RTT packet. 1-RTT packets that arrive earlier
  are held (`max_buffered_early_one_rtt_packets`) and processed then.
- A local error sends CONNECTION_CLOSE once (CRYPTO_ERROR 0x0100 plus the
  alert for a `HandshakeFailure`) and closes the connection. The idle
  timeout (the smaller of both endpoints') and `handshake_timeout` close it
  silently. Unacknowledged CRYPTO data and HANDSHAKE_DONE are sent again
  after a fixed probe timeout of three times an initial RTT of 333 ms; RFC
  9002's loss recovery and congestion control are a later step.
- After the handshake, 1-RTT packets are opened and acknowledged; STREAM and
  the other application frames are parsed and checked, then ignored until
  the stream layer lands.

## Limits

| Preset | CRYPTO bytes per level | Idle timeout | Handshake timeout | ACK ranges | Early 1-RTT packets | DATAGRAM frame size |
|---|---|---|---|---|---|---|
| `PUBLIC_SERVER` | 16,384 | 30 s | 10 s | 32 | 4 | 1,200 |
| `INTERNAL_SERVER` | 65,536 | 2 min | 10 s | 64 | 16 | 65,535 |

`ConnectionLimits.custom` starts from `PUBLIC_SERVER` and changes only the
values given. The MUSTs the code enforces, and the specs that prove each,
are listed in `spec/requirements/quic.tsv`.
