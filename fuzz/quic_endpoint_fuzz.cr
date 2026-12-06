require "../src/mica/quic"

# Datagrams for Mica::QUIC::ServerEndpoint, used by
# fuzz/quic_endpoint_campaign.cr: random bytes, long headers of random
# versions, version 1 Initials (well-formed from a fake client, with
# tokens that are absent, garbage, Retry tokens the endpoint issued, or
# NEW_TOKEN tokens, some bytes mutated), short headers for routed and
# unknown connection IDs, and Handshake and 0-RTT packets. The crypto is a
# deterministic stand-in, as in spec/quic/support.cr.
module QUICEndpointFuzz
  alias QUIC = Mica::QUIC

  # An XOR keystream and a checksum tag instead of an AEAD.
  class XorPacketProtector < QUIC::PacketProtector
    def initialize(@key : UInt8)
    end

    def tag_bytesize : Int32
      16
    end

    def seal(packet_number : UInt64, header : Bytes, plaintext : Bytes) : Bytes
      sealed = Bytes.new(plaintext.size + 16)
      plaintext.each_with_index { |byte, index| sealed[index] = byte ^ keystream_byte(packet_number, index) }
      sealed[plaintext.size, 16].copy_from(tag(packet_number, header, plaintext))
      sealed
    end

    def open(packet_number : UInt64, header : Bytes, ciphertext_and_tag : Bytes) : Bytes?
      return nil if ciphertext_and_tag.size < 16
      ciphertext_bytesize = ciphertext_and_tag.size - 16
      plaintext = Bytes.new(ciphertext_bytesize) { |index| ciphertext_and_tag[index] ^ keystream_byte(packet_number, index) }
      return nil unless tag(packet_number, header, plaintext) == ciphertext_and_tag[ciphertext_bytesize, 16]
      plaintext
    end

    def header_protection_mask(sample : Bytes) : Bytes
      mask = Bytes.new(5)
      header_protection_mask(sample, into: mask)
      mask
    end

    def header_protection_mask(sample : Bytes, into mask : Bytes) : Nil
      5.times { |index| mask[index] = sample[index] ^ @key ^ (index * 37).to_u8 }
    end

    private def keystream_byte(packet_number : UInt64, index : Int32) : UInt8
      (@key.to_u64 &* 131 &+ packet_number &* 17 &+ index.to_u64 &* 7).to_u8!
    end

    private def tag(packet_number : UInt64, header : Bytes, plaintext : Bytes) : Bytes
      Bytes.new(16) do |index|
        hash = 0xcbf2_9ce4_8422_2325_u64 &+ index.to_u64 &+ @key &+ packet_number
        header.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
        plaintext.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
        (hash >> 24).to_u8!
      end
    end
  end

  CLIENT_INITIAL_KEY = 0x10_u8
  SERVER_INITIAL_KEY = 0x20_u8

  class InitialKeysProvider < QUIC::InitialKeysProvider
    def initial_keys_for(client_destination_connection_id : Bytes) : QUIC::InstalledKeys
      QUIC::InstalledKeys.new(QUIC::EncryptionLevel::Initial, XorPacketProtector.new(CLIENT_INITIAL_KEY),
        XorPacketProtector.new(SERVER_INITIAL_KEY))
    end
  end

  # A handshake that reads the client's transport parameters from its
  # first CRYPTO bytes and never completes.
  class HandshakeDriver < QUIC::HandshakeDriver
    @peer_transport_parameters : Bytes? = nil

    def receive_crypto_data(level : QUIC::EncryptionLevel, data : Bytes) : Nil
      @peer_transport_parameters ||= data.dup if level.initial?
    end

    def take_crypto_data_to_send(level : QUIC::EncryptionLevel) : Bytes
      level.initial? && @peer_transport_parameters ? Bytes.new(64, 0x53_u8) : Bytes.empty
    end

    def take_list_of_installed_keys : Array(QUIC::InstalledKeys)
      [] of QUIC::InstalledKeys
    end

    def complete? : Bool
      false
    end

    def peer_transport_parameters : Bytes?
      @peer_transport_parameters
    end

    def alpn_protocol : String?
      nil
    end

    def wipe : Nil
    end
  end

  class EndpointSecrets < QUIC::EndpointSecrets
    def retry_integrity_tag(original_destination_connection_id : Bytes, retry_packet_without_tag : Bytes) : Bytes
      QUICEndpointFuzz.digest(0x01_u8, original_destination_connection_id, retry_packet_without_tag)
    end

    def seal_token(plaintext : Bytes) : Bytes
      sealed = Bytes.new(plaintext.size + 16)
      plaintext.each_with_index { |byte, index| sealed[index] = byte ^ (index &* 29 &+ 11).to_u8! }
      sealed[plaintext.size, 16].copy_from(QUICEndpointFuzz.digest(0x02_u8, plaintext, Bytes.empty))
      sealed
    end

    def open_token(token : Bytes) : Bytes?
      return nil if token.size < 16
      plaintext = Bytes.new(token.size - 16) { |index| token[index] ^ (index &* 29 &+ 11).to_u8! }
      return nil unless QUICEndpointFuzz.digest(0x02_u8, plaintext, Bytes.empty) == token[plaintext.size, 16]
      plaintext
    end

    def stateless_reset_token(connection_id : Bytes) : Bytes
      QUICEndpointFuzz.digest(0x03_u8, connection_id, Bytes.empty)
    end
  end

  def self.digest(key : UInt8, first_part : Bytes, second_part : Bytes) : Bytes
    Bytes.new(16) do |index|
      hash = 0xcbf2_9ce4_8422_2325_u64 &+ index.to_u64 &* 0x9e37_79b9_u64 &+ key
      first_part.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
      hash = (hash ^ 0xff_u64) &* 0x0100_0000_01b3_u64
      second_part.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
      (hash >> 29).to_u8!
    end
  end

  LIST_OF_ADDRESSES = [
    QUIC::PeerAddress.new(Bytes[192, 0, 2, 1], 40_000_u16),
    QUIC::PeerAddress.new(Bytes[192, 0, 2, 1], 40_001_u16),
    QUIC::PeerAddress.new(Bytes[198, 51, 100, 9], 443_u16),
    QUIC::PeerAddress.new(Bytes.new(16, 0x20_u8), 8_443_u16),
  ]

  # Returns a protected client Initial of *datagram_bytesize* bytes
  # carrying the client's transport parameters in a CRYPTO frame.
  def self.client_initial(random : Random, destination_connection_id : Bytes, source_connection_id : Bytes,
                          token : Bytes, datagram_bytesize : Int32) : Bytes
    parameters = QUIC::TransportParameters.new(initial_source_connection_id: source_connection_id,
      initial_max_data: 65_536_u64).encode
    payload = IO::Memory.new
    QUIC::CryptoFrame.new(0_u64, parameters).write(payload)
    header_bytesize = 1 + 4 + 1 + destination_connection_id.size + 1 + source_connection_id.size +
                      QUIC::VariableLengthInteger.bytesize_of(token.size.to_u64) + token.size + 2 + 1
    padding = datagram_bytesize - header_bytesize - payload.size - 16
    padding.times { payload.write_byte(0_u8) } if padding > 0
    plaintext = payload.to_slice
    protector = XorPacketProtector.new(CLIENT_INITIAL_KEY)
    header = QUIC::PacketHeader.long(QUIC::PacketType::Initial, destination_connection_id: destination_connection_id,
      source_connection_id: source_connection_id, packet_number_bytesize: 1,
      length: (1 + plaintext.size + 16).to_u64, token: token)
    header_io = IO::Memory.new
    header.write(header_io, length_field_bytesize: 2)
    packet_number_offset = header_io.size
    packet_number = random.rand(0_u64..3_u64)
    QUIC::PacketNumber.write(header_io, packet_number, 1)
    associated_data = header_io.to_slice
    sealed = protector.seal(packet_number, associated_data, plaintext)
    packet = Bytes.new(associated_data.size + sealed.size)
    packet.copy_from(associated_data)
    packet[associated_data.size, sealed.size].copy_from(sealed)
    mask = protector.header_protection_mask(packet[packet_number_offset + 4, 16])
    packet[0] ^= mask[0] & 0x0f_u8
    packet[packet_number_offset] ^= mask[1]
    packet
  end

  # Returns one random datagram for *endpoint*. *list_of_known_tokens*
  # holds tokens the endpoint issued in Retry packets, with the
  # Destination Connection ID each Retry named.
  def self.random_datagram(random : Random, endpoint : QUIC::ServerEndpoint, secrets : EndpointSecrets,
                           list_of_retries : Array({Bytes, Bytes}), wall_clock_time : Time) : Bytes
    datagram = case random.rand(10)
               when 0 then random.random_bytes(random.rand(0..1_500))
               when 1 then unknown_version_datagram(random)
               when 2 then short_header_datagram(random, endpoint)
               when 3 then other_long_header_datagram(random)
               else        initial_datagram(random, secrets, list_of_retries, wall_clock_time)
               end
    if random.rand(5) == 0 && !datagram.empty?
      random.rand(1..4).times { datagram[random.rand(datagram.size)] = random.rand(256).to_u8 }
    end
    datagram
  end

  private def self.random_connection_id(random : Random, bytesize : Int32 = random.rand(0..20)) : Bytes
    random.rand(3) == 0 ? Bytes.new(bytesize, random.rand(4).to_u8) : random.random_bytes(bytesize)
  end

  private def self.unknown_version_datagram(random : Random) : Bytes
    io = IO::Memory.new
    io.write_byte(0x80_u8 | random.rand(0x80).to_u8)
    version = random.rand(4) == 0 ? 0_u32 : random.rand(UInt32::MAX)
    io.write_bytes(version, IO::ByteFormat::BigEndian)
    2.times do
      connection_id = random_connection_id(random, random.rand(0..255))
      io.write_byte(connection_id.size.to_u8)
      io.write(connection_id)
    end
    target = random.rand(2) == 0 ? random.rand(1_190..1_210) : random.rand(0..1_500)
    while io.size < target
      io.write_byte(random.rand(256).to_u8)
    end
    io.to_slice
  end

  private def self.short_header_datagram(random : Random, endpoint : QUIC::ServerEndpoint) : Bytes
    bytesize = random.rand(1..120)
    datagram = random.random_bytes(bytesize)
    datagram[0] = 0x40_u8 | (datagram[0] & 0x3f_u8)
    known_connection_ids = [] of Bytes
    endpoint.each_connection { |connection| known_connection_ids << connection.local_connection_id }
    if !known_connection_ids.empty? && random.rand(2) == 0 && bytesize > 8
      datagram[1, 8].copy_from(known_connection_ids.sample(random))
    end
    datagram
  end

  private def self.other_long_header_datagram(random : Random) : Bytes
    type_bits = random.rand(1..3).to_u8
    io = IO::Memory.new
    io.write_byte(0xc0_u8 | (type_bits << 4) | random.rand(16).to_u8)
    io.write_bytes(QUIC::VERSION_1, IO::ByteFormat::BigEndian)
    2.times do
      connection_id = random_connection_id(random)
      io.write_byte(connection_id.size.to_u8)
      io.write(connection_id)
    end
    random.rand(0..1_300).times { io.write_byte(random.rand(256).to_u8) }
    io.to_slice
  end

  private def self.initial_datagram(random : Random, secrets : EndpointSecrets, list_of_retries : Array({Bytes, Bytes}),
                                    wall_clock_time : Time) : Bytes
    destination_connection_id = random_connection_id(random, random.rand(6..20))
    token = Bytes.empty
    case random.rand(6)
    when 0
      token = random.random_bytes(random.rand(1..80))
    when 1, 2
      unless list_of_retries.empty?
        retry_destination_connection_id, retry_token = list_of_retries.sample(random)
        destination_connection_id = random.rand(4) == 0 ? random_connection_id(random, 8) : retry_destination_connection_id
        token = retry_token
      end
    when 3
      address = LIST_OF_ADDRESSES.sample(random)
      issued_at = wall_clock_time - random.rand(0..200_000).seconds
      token = secrets.seal_token(QUIC::AddressValidationToken.for_new_token(client_ip_address_bytes: address.ip_address_bytes,
        issued_at: issued_at).encode)
    when 4
      # A token that opens but whose plaintext is random.
      token = secrets.seal_token(random.random_bytes(random.rand(0..60)))
    end
    datagram_bytesize = random.rand(4) == 0 ? random.rand(1_100..1_250) : 1_200
    client_initial(random, destination_connection_id, random_connection_id(random), token, datagram_bytesize)
  end

  # Records the Retry packets in *list_of_datagrams* (their Source
  # Connection ID and token) so later Initials can follow them.
  def self.record_retries(list_of_datagrams : Array({Bytes, QUIC::PeerAddress}), list_of_retries : Array({Bytes, Bytes})) : Nil
    list_of_datagrams.each do |datagram, _|
      next unless datagram.size > 0 && datagram[0] & 0xf0_u8 == 0xf0_u8
      header = QUIC::PacketHeader.parse(datagram, short_header_connection_id_bytesize: 8).header
      list_of_retries << {header.source_connection_id, header.token} if header.packet_type.retry?
      list_of_retries.shift if list_of_retries.size > 32
    end
  end
end
