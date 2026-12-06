module Mica::QUIC
  # The three encryption levels of a server connection (RFC 9001, section
  # 4), one per packet number space. Mica does not accept 0-RTT, so early
  # data has no level here.
  enum EncryptionLevel
    Initial
    Handshake
    Application
  end

  # Packet protection for one direction of one encryption level (RFC 9001,
  # section 5). Mica holds no keys: an adapter subclasses this and delegates
  # to its crypto library (Amber adapts `Beryl::QUIC::PacketProtection`).
  abstract class PacketProtector
    # Returns the bytes the AEAD's authentication tag adds (16 for every
    # QUIC version 1 cipher suite).
    abstract def tag_bytesize : Int32

    # Returns *plaintext* encrypted for *packet_number*, with *header* (the
    # packet's bytes up to and including the unprotected packet number) as
    # associated data: the ciphertext followed by the tag.
    abstract def seal(packet_number : UInt64, header : Bytes, plaintext : Bytes) : Bytes

    # Returns the plaintext of *ciphertext_and_tag*, or nil when
    # authentication fails.
    abstract def open(packet_number : UInt64, header : Bytes, ciphertext_and_tag : Bytes) : Bytes?

    # Returns the 5-byte header protection mask for a 16-byte *sample* of
    # the protected payload (RFC 9001, section 5.4).
    abstract def header_protection_mask(sample : Bytes) : Bytes

    # Writes the 5-byte mask for *sample* into *mask*, so a connection can
    # reuse one buffer for every packet.
    abstract def header_protection_mask(sample : Bytes, into mask : Bytes) : Nil
  end

  # Keys for one encryption level, both directions, as a `HandshakeDriver`
  # (or the Initial keys provider) hands them to the connection.
  record InstalledKeys, level : EncryptionLevel, read_protector : PacketProtector, write_protector : PacketProtector

  # Derives the Initial keys (RFC 9001, section 5.2) from the Destination
  # Connection ID of the client's Initial packets. An adapter subclasses
  # this (Amber calls `Beryl::QUIC::PacketProtection.initial_pair_for_server`).
  abstract class InitialKeysProvider
    # Returns the server's Initial keys: read keys for the client's packets
    # and write keys for its own. *client_destination_connection_id* is the
    # Destination Connection ID the client's Initial carries (after a Retry,
    # the client's new one).
    abstract def initial_keys_for(client_destination_connection_id : Bytes) : InstalledKeys
  end

  # The TLS 1.3 server handshake as QUIC carries it (RFC 9001, section 4),
  # sans-IO. Mica feeds it CRYPTO data per level and sends what it returns;
  # an adapter subclasses this (Amber adapts `Beryl::QUIC::ServerHandshake`).
  abstract class HandshakeDriver
    # Takes CRYPTO data of *level*, in order. Raises `HandshakeFailure` with
    # the TLS alert when the handshake fails.
    abstract def receive_crypto_data(level : EncryptionLevel, data : Bytes) : Nil

    # Returns the CRYPTO data waiting to be sent at *level* (empty when none
    # waits) and forgets it.
    abstract def take_crypto_data_to_send(level : EncryptionLevel) : Bytes

    # Returns the keys installed since the last call and forgets them.
    abstract def take_list_of_installed_keys : Array(InstalledKeys)

    # Returns true once the handshake has completed (the client's Finished
    # was verified).
    abstract def complete? : Bool

    # Returns the client's encoded transport parameters once the ClientHello
    # was read, nil before.
    abstract def peer_transport_parameters : Bytes?

    # Returns the negotiated ALPN protocol, nil before it is chosen.
    abstract def alpn_protocol : String?

    # Erases the handshake's secrets. The connection calls it once, when it
    # closes or is abandoned for any reason.
    abstract def wipe : Nil
  end
end

module Mica::QUIC
  # The secrets a `ServerEndpoint` keeps across its connections: the Retry
  # Integrity Tag (RFC 9001, section 5.8), the AEAD that seals
  # address-validation tokens (RFC 9000, section 8.1), and the keyed
  # function that gives each connection ID its stateless reset token
  # (section 10.3.2). Mica holds no keys: an adapter subclasses this (Amber
  # adapts Beryl's implementation, keyed from the app's
  # `server.http3.secret_key_base`).
  abstract class EndpointSecrets
    # Returns the 16-byte Retry Integrity Tag of *retry_packet_without_tag*
    # (the Retry packet up to the tag), for a Retry answering an Initial
    # whose Destination Connection ID was *original_destination_connection_id*
    # (RFC 9001, section 5.8).
    abstract def retry_integrity_tag(original_destination_connection_id : Bytes, retry_packet_without_tag : Bytes) : Bytes

    # Returns *plaintext* sealed under the current token key: confidential
    # and authenticated, so only this endpoint (or another holding the same
    # key) can open it.
    abstract def seal_token(plaintext : Bytes) : Bytes

    # Returns the plaintext of *token*, or nil when it was not sealed under
    # a token key this endpoint still accepts or was altered.
    abstract def open_token(token : Bytes) : Bytes?

    # Returns the 16-byte stateless reset token for *connection_id*. It
    # depends only on the connection ID and a key that survives restarts,
    # so a restarted endpoint can reset connections it no longer knows
    # (RFC 9000, section 10.3.2).
    abstract def stateless_reset_token(connection_id : Bytes) : Bytes
  end
end
