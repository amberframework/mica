module Mica::QUIC
  # Builds the packets a server endpoint sends without a connection: Version
  # Negotiation (RFC 9000, section 17.2.1), Retry (section 17.2.5) and the
  # stateless reset (section 10.3). `ServerEndpoint` calls these; the random
  # bits come from the `Random` it is given.
  module EndpointPacketBuilder
    # The smallest stateless reset: a first byte and at least 4 more bytes
    # of unpredictable bits (38 bits after the two fixed ones), then the
    # 16-byte token (RFC 9000, section 10.3). A packet this size or smaller
    # is never answered with a reset, which also ends reset loops (section
    # 10.3.3).
    MINIMUM_STATELESS_RESET_BYTESIZE = 21

    # Resets are no larger than this, so a reset never amplifies, while
    # still looking like a short-header packet with a connection ID of up to
    # 20 bytes (RFC 9000, section 10.3).
    MAXIMUM_STATELESS_RESET_BYTESIZE = 1 + MAXIMUM_CONNECTION_ID_BYTESIZE + 22

    # Returns a Version Negotiation packet answering a long-header packet of
    # an unsupported version: its connection IDs swapped (the client's
    # Source Connection ID as the Destination Connection ID, section
    # 17.2.1), listing version 1 and one reserved greasing version of the
    # form 0x?a?a?a?a (section 15) so clients keep tolerating unknown
    # versions.
    def self.version_negotiation_packet(*, client_destination_connection_id : Bytes, client_source_connection_id : Bytes,
                                        random : Random) : Bytes
      greasing_version = (random.rand(UInt32::MAX) & 0xf0f0_f0f0_u32) | 0x0a0a_0a0a_u32
      PacketHeader.version_negotiation(destination_connection_id: client_source_connection_id,
        source_connection_id: client_destination_connection_id,
        list_of_supported_versions: [VERSION_1, greasing_version],
        unused_bits: random.rand(0x80).to_u8).to_slice
    end

    # Returns a Retry packet to the client's Source Connection ID, from
    # *retry_source_connection_id*, carrying *token*, with the integrity tag
    # *endpoint_secrets* computes over it (RFC 9001, section 5.8).
    # *unused_bits* fills the low four bits of the first byte.
    def self.retry_packet(*, client_source_connection_id : Bytes, retry_source_connection_id : Bytes, token : Bytes,
                          original_destination_connection_id : Bytes, endpoint_secrets : EndpointSecrets,
                          unused_bits : UInt8 = 0_u8) : Bytes
      raise ArgumentError.new("a Retry carries a token") if token.empty?
      header = PacketHeader.retry(destination_connection_id: client_source_connection_id,
        source_connection_id: retry_source_connection_id, token: token,
        retry_integrity_tag: Bytes.new(RETRY_INTEGRITY_TAG_BYTESIZE))
      header = header.with_first_byte(0xf0_u8 | (unused_bits & 0x0f_u8))
      packet = header.to_slice
      packet_without_tag = packet[0, packet.size - RETRY_INTEGRITY_TAG_BYTESIZE]
      tag = endpoint_secrets.retry_integrity_tag(original_destination_connection_id, packet_without_tag)
      raise ArgumentError.new("a Retry Integrity Tag is 16 bytes") unless tag.size == RETRY_INTEGRITY_TAG_BYTESIZE
      packet[packet_without_tag.size, RETRY_INTEGRITY_TAG_BYTESIZE].copy_from(tag)
      packet
    end

    # Returns a stateless reset answering a packet of *triggering_packet_bytesize*
    # bytes, ending in *stateless_reset_token*, or nil when that packet is
    # too small to answer (RFC 9000, section 10.3.3). The reset is one byte
    # smaller than the triggering packet, at most
    # `MAXIMUM_STATELESS_RESET_BYTESIZE`, and at least
    # `MINIMUM_STATELESS_RESET_BYTESIZE`. Every bit before the token is
    # random except the first byte's 0b01 (a short header with its fixed
    # bit), so the reset cannot be told from a 1-RTT packet.
    def self.stateless_reset_packet(*, triggering_packet_bytesize : Int32, stateless_reset_token : Bytes,
                                    random : Random) : Bytes?
      unless stateless_reset_token.size == STATELESS_RESET_TOKEN_BYTESIZE
        raise ArgumentError.new("a stateless reset token is 16 bytes")
      end
      return nil if triggering_packet_bytesize <= MINIMUM_STATELESS_RESET_BYTESIZE
      bytesize = Math.min(triggering_packet_bytesize - 1, MAXIMUM_STATELESS_RESET_BYTESIZE)
      packet = Bytes.new(bytesize)
      random.random_bytes(packet[0, bytesize - STATELESS_RESET_TOKEN_BYTESIZE])
      packet[0] = 0x40_u8 | (packet[0] & 0x3f_u8)
      packet[bytesize - STATELESS_RESET_TOKEN_BYTESIZE, STATELESS_RESET_TOKEN_BYTESIZE].copy_from(stateless_reset_token)
      packet
    end

    # Returns a client Initial-level CONNECTION_CLOSE with *error_code*,
    # sealed with the Initial keys for the client's Destination Connection
    # ID, in a datagram padded to 1,200 bytes. A server sends it with no
    # connection state, for instance for INVALID_TOKEN (RFC 9000, section
    # 8.1.2), so it enters no closing period.
    def self.initial_connection_close_packet(*, client_source_connection_id : Bytes, server_source_connection_id : Bytes,
                                             write_protector : PacketProtector, error_code : TransportErrorCode,
                                             reason_phrase : String) : Bytes
      packet_number = 0_u64
      packet_number_bytesize = 1
      payload = IO::Memory.new
      ConnectionCloseFrame.new(error_code.value, reason_phrase.to_slice).write(payload)
      header_bytesize_estimate = 1 + 4 + 1 + client_source_connection_id.size + 1 + server_source_connection_id.size + 1 + 2
      padding_bytesize = MINIMUM_INITIAL_DATAGRAM_BYTESIZE - header_bytesize_estimate - packet_number_bytesize -
                         payload.size - write_protector.tag_bytesize
      padding_bytesize.times { payload.write_byte(0_u8) } if padding_bytesize > 0
      plaintext = payload.to_slice
      header = PacketHeader.long(PacketType::Initial, destination_connection_id: client_source_connection_id,
        source_connection_id: server_source_connection_id, packet_number_bytesize: packet_number_bytesize,
        length: (packet_number_bytesize + plaintext.size + write_protector.tag_bytesize).to_u64)
      header_io = IO::Memory.new
      header.write(header_io, length_field_bytesize: 2)
      packet_number_offset = header_io.size
      PacketNumber.write(header_io, packet_number, packet_number_bytesize)
      associated_data = header_io.to_slice
      sealed = write_protector.seal(packet_number, associated_data, plaintext)
      packet = Bytes.new(associated_data.size + sealed.size)
      packet.copy_from(associated_data)
      packet[associated_data.size, sealed.size].copy_from(sealed)
      mask = write_protector.header_protection_mask(packet[packet_number_offset + 4, HEADER_PROTECTION_SAMPLE_BYTESIZE])
      packet[0] ^= mask[0] & 0x0f_u8
      packet[packet_number_offset] ^= mask[1]
      packet
    end
  end
end
