require "../spec_helper"
require "../../src/mica/quic"

alias QUIC = Mica::QUIC

module QUICSpec
  # Returns the bytes of a hex string, ignoring whitespace.
  def self.hex(text : String) : Bytes
    text.gsub(/\s/, "").hexbytes
  end

  # A stand-in for an AEAD that keeps the spec free of real cryptography:
  # an XOR keystream from the key and packet number, and a 16-byte checksum
  # tag over the key, packet number, associated data and plaintext.
  class XorPacketProtector < QUIC::PacketProtector
    getter key : UInt8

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
      plaintext = Bytes.new(ciphertext_bytesize)
      ciphertext_bytesize.times { |index| plaintext[index] = ciphertext_and_tag[index] ^ keystream_byte(packet_number, index) }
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
      Bytes.new(16) do |half_index|
        hash = 0xcbf2_9ce4_8422_2325_u64 &+ half_index.to_u64 &+ @key &+ packet_number
        header.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
        plaintext.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
        (hash >> 24).to_u8!
      end
    end
  end

  # The client writes with key 0x10 + level and the server with 0x20 + level.
  def self.client_write_key(level : QUIC::EncryptionLevel) : UInt8
    (0x10 + level.value).to_u8
  end

  def self.server_write_key(level : QUIC::EncryptionLevel) : UInt8
    (0x20 + level.value).to_u8
  end

  def self.server_keys(level : QUIC::EncryptionLevel) : QUIC::InstalledKeys
    QUIC::InstalledKeys.new(level, XorPacketProtector.new(client_write_key(level)),
      XorPacketProtector.new(server_write_key(level)))
  end

  class FakeInitialKeysProvider < QUIC::InitialKeysProvider
    getter list_of_requested_connection_ids = [] of Bytes

    def initial_keys_for(client_destination_connection_id : Bytes) : QUIC::InstalledKeys
      @list_of_requested_connection_ids << client_destination_connection_id.dup
      QUICSpec.server_keys(QUIC::EncryptionLevel::Initial)
    end
  end

  # Handshake messages in the fake TLS: a type byte, a 3-byte length and
  # the body. A ClientHello (1) carries the client's transport parameters;
  # a Finished (20) completes the handshake.
  CLIENT_HELLO =  1_u8
  SERVER_HELLO =  2_u8
  CERTIFICATE  = 11_u8
  FINISHED     = 20_u8

  def self.handshake_message(type : UInt8, body : Bytes) : Bytes
    io = IO::Memory.new
    io.write_byte(type)
    io.write_byte((body.size >> 16).to_u8!)
    io.write_byte((body.size >> 8).to_u8!)
    io.write_byte(body.size.to_u8!)
    io.write(body)
    io.to_slice
  end

  # A server handshake that answers a ClientHello with a ServerHello at the
  # Initial level and *certificate_bytesize* bytes at the Handshake level,
  # and completes on the client's Finished.
  class FakeHandshakeDriver < QUIC::HandshakeDriver
    getter local_transport_parameters : Bytes
    getter list_of_received_messages = [] of {QUIC::EncryptionLevel, UInt8}
    property alert_to_fail_with : UInt8? = nil
    # The transport error code the failure names, when not CRYPTO_ERROR.
    property transport_error_code_to_fail_with : UInt64? = nil
    @buffers = Hash(QUIC::EncryptionLevel, IO::Memory).new { |hash, level| hash[level] = IO::Memory.new }
    @outgoing = Hash(QUIC::EncryptionLevel, IO::Memory).new { |hash, level| hash[level] = IO::Memory.new }
    @installed = [] of QUIC::InstalledKeys
    @complete = false
    @peer_transport_parameters : Bytes? = nil

    def initialize(@local_transport_parameters : Bytes, @certificate_bytesize : Int32 = 1_500)
    end

    def receive_crypto_data(level : QUIC::EncryptionLevel, data : Bytes) : Nil
      buffer = @buffers[level]
      buffer.write(data)
      bytes = buffer.to_slice
      while bytes.size >= 4
        length = (bytes[1].to_i32 << 16) | (bytes[2].to_i32 << 8) | bytes[3]
        break if bytes.size < 4 + length
        handle_message(level, bytes[0], bytes[4, length])
        bytes = bytes[4 + length..]
      end
      remaining = bytes.dup
      @buffers[level] = IO::Memory.new.tap(&.write(remaining))
    end

    private def handle_message(level : QUIC::EncryptionLevel, type : UInt8, body : Bytes) : Nil
      @list_of_received_messages << {level, type}
      if alert = @alert_to_fail_with
        raise QUIC::HandshakeFailure.new(alert, transport_error_code: @transport_error_code_to_fail_with)
      end
      if type == CLIENT_HELLO && level.initial?
        @peer_transport_parameters = body.dup
        @outgoing[QUIC::EncryptionLevel::Initial].write(QUICSpec.handshake_message(SERVER_HELLO, Bytes.new(90, 0x53)))
        @installed << QUICSpec.server_keys(QUIC::EncryptionLevel::Handshake)
        @outgoing[QUIC::EncryptionLevel::Handshake].write(QUICSpec.handshake_message(CERTIFICATE,
          Bytes.new(@certificate_bytesize) { |index| (index % 251).to_u8 }))
        @installed << QUICSpec.server_keys(QUIC::EncryptionLevel::Application)
      elsif type == FINISHED && level.handshake?
        @complete = true
      end
    end

    def take_crypto_data_to_send(level : QUIC::EncryptionLevel) : Bytes
      bytes = @outgoing[level].to_slice.dup
      @outgoing[level] = IO::Memory.new
      bytes
    end

    def take_list_of_installed_keys : Array(QUIC::InstalledKeys)
      list = @installed
      @installed = [] of QUIC::InstalledKeys
      list
    end

    def complete? : Bool
      @complete
    end

    def peer_transport_parameters : Bytes?
      @peer_transport_parameters
    end

    def alpn_protocol : String?
      "h3" if @peer_transport_parameters
    end

    getter wipe_count = 0

    def wipe : Nil
      @wipe_count += 1
    end
  end

  # One packet the fake client opened.
  record OpenedPacket, packet_type : QUIC::PacketType, packet_number : UInt64, list_of_frames : Array(QUIC::Frame)

  # A client built from the spec's side of the fake crypto: it sends
  # Initial, Handshake and 1-RTT packets and opens the server's.
  class FakeClient
    getter source_connection_id : Bytes = Bytes[0xc1, 0xc2, 0xc3, 0xc4, 0xc5]
    getter original_destination_connection_id : Bytes = Bytes[1, 2, 3, 4, 5, 6, 7, 8]
    property destination_connection_id : Bytes
    # The token its Initial packets carry (RFC 9000, section 17.2.2).
    property initial_token : Bytes = Bytes.empty
    getter list_of_received_crypto_bytes = Hash(QUIC::EncryptionLevel, IO::Memory).new { |hash, level| hash[level] = IO::Memory.new }
    # When true, CRYPTO data may arrive out of order or twice (as it does
    # on a lossy path); when false, anything but the next byte is an error.
    property? accepts_reordered_crypto : Bool = false
    @next_packet_numbers = Hash(QUIC::EncryptionLevel, UInt64).new(0_u64)
    @largest_received = {} of QUIC::EncryptionLevel => UInt64
    @list_of_received_packet_numbers = Hash(QUIC::EncryptionLevel, Array(UInt64)).new { |hash, level| hash[level] = [] of UInt64 }
    @pending_crypto_by_level = Hash(QUIC::EncryptionLevel, Hash(UInt64, Bytes)).new { |hash, level| hash[level] = {} of UInt64 => Bytes }

    def initialize
      @destination_connection_id = @original_destination_connection_id
    end

    def transport_parameters(initial_source_connection_id : Bytes = source_connection_id) : Bytes
      QUIC::TransportParameters.new(initial_source_connection_id: initial_source_connection_id,
        initial_max_data: 65_536_u64, max_idle_timeout_milliseconds: 20_000_u64).encode
    end

    def client_hello(parameters : Bytes = transport_parameters) : Bytes
      QUICSpec.handshake_message(CLIENT_HELLO, parameters)
    end

    def finished : Bytes
      QUICSpec.handshake_message(FINISHED, Bytes.new(32, 0x46))
    end

    # Returns one protected packet of *level* carrying *frames*, padded with
    # *padding_bytesize* PADDING bytes. *first_byte_bits* are ORed into the
    # unprotected first byte (to set reserved bits).
    def packet(level : QUIC::EncryptionLevel, list_of_frames : Array(QUIC::Frame), padding_bytesize : Int32 = 0,
               first_byte_bits : UInt8 = 0_u8) : Bytes
      packet_number = @next_packet_numbers[level]
      @next_packet_numbers[level] = packet_number + 1
      payload = IO::Memory.new
      list_of_frames.each(&.write(payload))
      padding_bytesize.times { payload.write_byte(0_u8) }
      while payload.size < 3
        payload.write_byte(0_u8)
      end
      plaintext = payload.to_slice
      protector = XorPacketProtector.new(QUICSpec.client_write_key(level))
      header = if level.application?
                 QUIC::PacketHeader.short(destination_connection_id: destination_connection_id, packet_number_bytesize: 1)
               else
                 type = level.initial? ? QUIC::PacketType::Initial : QUIC::PacketType::Handshake
                 QUIC::PacketHeader.long(type, destination_connection_id: destination_connection_id,
                   source_connection_id: source_connection_id, packet_number_bytesize: 1,
                   length: (1 + plaintext.size + 16).to_u64, token: level.initial? ? initial_token : Bytes.empty)
               end
      header = header.with_first_byte(header.first_byte | first_byte_bits)
      header_io = IO::Memory.new
      header.write(header_io)
      packet_number_offset = header_io.size
      QUIC::PacketNumber.write(header_io, packet_number, 1)
      associated_data = header_io.to_slice
      sealed = protector.seal(packet_number, associated_data, plaintext)
      packet = Bytes.new(associated_data.size + sealed.size)
      packet.copy_from(associated_data)
      packet[associated_data.size, sealed.size].copy_from(sealed)
      mask = protector.header_protection_mask(packet[packet_number_offset + 4, 16])
      packet[0] ^= mask[0] & (header.long_header? ? 0x0f_u8 : 0x1f_u8)
      packet[packet_number_offset] ^= mask[1]
      packet
    end

    # Returns an Initial datagram padded to *datagram_bytesize* bytes.
    def initial_datagram(list_of_frames : Array(QUIC::Frame), datagram_bytesize : Int32 = 1_200) : Bytes
      unpadded = packet_without_advancing(QUIC::EncryptionLevel::Initial, list_of_frames)
      padding = Math.max(datagram_bytesize - unpadded.size, 0)
      # The Length field grows by a byte once the packet passes 63 bytes.
      candidate = packet_without_advancing(QUIC::EncryptionLevel::Initial, list_of_frames, padding)
      padding -= candidate.size - datagram_bytesize if candidate.size > datagram_bytesize
      packet(QUIC::EncryptionLevel::Initial, list_of_frames, padding)
    end

    private def packet_without_advancing(level : QUIC::EncryptionLevel, list_of_frames : Array(QUIC::Frame),
                                         padding_bytesize : Int32 = 0) : Bytes
      saved = @next_packet_numbers[level]
      bytes = packet(level, list_of_frames, padding_bytesize)
      @next_packet_numbers[level] = saved
      bytes
    end

    # Opens every packet of *datagram* the client has keys for, records its
    # CRYPTO data, and returns the packets.
    def open_datagram(datagram : Bytes) : Array(OpenedPacket)
      list_of_opened = [] of OpenedPacket
      QUIC::PacketHeader.parse_list_of_coalesced_packets(datagram,
        short_header_connection_id_bytesize: source_connection_id.size).each do |packet|
        level = packet.header.packet_type.encryption_level
        next unless level
        protector = XorPacketProtector.new(QUICSpec.server_write_key(level))
        offset = packet.packet_number_offset
        mask = protector.header_protection_mask(packet.bytes[offset + 4, 16])
        first_byte = packet.header.first_byte ^ (mask[0] & (packet.header.long_header? ? 0x0f_u8 : 0x1f_u8))
        packet_number_bytesize = (first_byte & 0x03).to_i32 + 1
        associated_data = packet.bytes[0, offset + packet_number_bytesize].dup
        associated_data[0] = first_byte
        packet_number_bytesize.times { |index| associated_data[offset + index] ^= mask[1 + index] }
        truncated = QUIC::PacketNumber.read_truncated(associated_data[offset, packet_number_bytesize])
        packet_number = QUIC::PacketNumber.decode(truncated, packet_number_bytesize, @largest_received[level]?)
        largest_so_far = @largest_received[level]?
        @largest_received[level] = packet_number if largest_so_far.nil? || packet_number > largest_so_far
        @list_of_received_packet_numbers[level] << packet_number
        plaintext = protector.open(packet_number, associated_data, packet.bytes[(offset + packet_number_bytesize)..])
        raise "the client could not open a #{level} packet" unless plaintext
        list_of_frames = QUIC::FrameParser.parse_list_of_frames(plaintext, packet.header.packet_type)
        list_of_frames.each do |frame|
          if frame.is_a?(QUIC::CryptoFrame)
            if accepts_reordered_crypto?
              receive_reordered_crypto(level, frame.offset, frame.crypto_data)
            else
              buffer = list_of_received_crypto_bytes[level]
              raise "the fake client expects CRYPTO in order" unless frame.offset == buffer.size
              buffer.write(frame.crypto_data)
            end
          end
        end
        list_of_opened << OpenedPacket.new(packet.header.packet_type, packet_number, list_of_frames)
      end
      list_of_opened
    end

    # Returns an ACK frame for every packet of *level* opened so far, nil
    # before one.
    def ack_frame_for(level : QUIC::EncryptionLevel, ecn_counts : QUIC::EcnCounts? = nil) : QUIC::AckFrame?
      list_of_packet_numbers = @list_of_received_packet_numbers[level].uniq.sort!.reverse!
      return nil if list_of_packet_numbers.empty?
      list_of_ranges = [] of {UInt64, UInt64}
      list_of_packet_numbers.each do |packet_number|
        last_range = list_of_ranges.last?
        if last_range && last_range[0] == packet_number + 1
          list_of_ranges[-1] = {packet_number, last_range[1]}
        else
          list_of_ranges << {packet_number, packet_number}
        end
      end
      frame = QUIC::AckFrame.from_list_of_packet_number_ranges(list_of_ranges, 0_u64)
      QUIC::AckFrame.new(frame.largest_acknowledged, 0_u64, frame.first_ack_range, frame.list_of_ack_ranges, ecn_counts)
    end

    # Returns `ack_frame_for` and raises when no packet of *level* was opened.
    def ack_frame_for!(level : QUIC::EncryptionLevel, ecn_counts : QUIC::EcnCounts? = nil) : QUIC::AckFrame
      ack_frame_for(level, ecn_counts) || raise "the fake client has opened no #{level} packet to acknowledge"
    end

    private def receive_reordered_crypto(level : QUIC::EncryptionLevel, offset : UInt64, crypto_data : Bytes) : Nil
      pending = @pending_crypto_by_level[level]
      existing = pending[offset]?
      pending[offset] = crypto_data.dup if existing.nil? || existing.size < crypto_data.size
      buffer = list_of_received_crypto_bytes[level]
      loop do
        contiguous_end = buffer.size.to_u64
        pending.reject! { |pending_offset, bytes| pending_offset + bytes.size <= contiguous_end }
        next_entry = pending.find { |pending_offset, _| pending_offset <= contiguous_end }
        break unless next_entry
        pending_offset, bytes = next_entry
        buffer.write(bytes[(contiguous_end - pending_offset).to_i32..])
      end
    end
  end

  # Sends the client's first Initial and returns the client, the server
  # connection and its driver.
  def self.start(limits : QUIC::ConnectionLimits = QUIC::ConnectionLimits::PUBLIC_SERVER, certificate_bytesize : Int32 = 1_500,
                 client : FakeClient = FakeClient.new,
                 client_hello : Bytes = client.client_hello,
                 congestion_controller : QUIC::CongestionController = QUIC::NewRenoCongestionController.new) : {FakeClient, QUIC::ServerConnection, FakeHandshakeDriver}
    datagram = client.initial_datagram([QUIC::CryptoFrame.new(0_u64, client_hello)] of QUIC::Frame)
    driver = nil
    connection = QUIC::ServerConnection.new(datagram, limits: limits, now: Time::Span.zero,
      local_connection_id: LOCAL_CONNECTION_ID, initial_keys_provider: FakeInitialKeysProvider.new,
      congestion_controller: congestion_controller) do |parameters|
      FakeHandshakeDriver.new(parameters, certificate_bytesize).tap { |created| driver = created }
    end
    {client, connection, driver || raise "no driver was built"}
  end

  LOCAL_CONNECTION_ID = Bytes[0x5e, 0x5e, 0x5e, 0x01, 0x02, 0x03, 0x04, 0x05]

  def self.datagrams(connection : QUIC::ServerConnection, now : Time::Span = Time::Span.zero) : Array(Bytes)
    list_of_datagrams = [] of Bytes
    connection.each_datagram_to_send(now) { |datagram| list_of_datagrams << datagram.dup }
    list_of_datagrams
  end

  # Runs the handshake to completion and returns the connection after the
  # server's HANDSHAKE_DONE datagram was read by the client.
  def self.complete_handshake(limits : QUIC::ConnectionLimits = QUIC::ConnectionLimits::PUBLIC_SERVER) : {FakeClient, QUIC::ServerConnection}
    client, connection, _ = start(limits)
    datagrams(connection).each { |datagram| client.open_datagram(datagram) }
    client.destination_connection_id = LOCAL_CONNECTION_ID
    finished = client.packet(QUIC::EncryptionLevel::Handshake, [QUIC::CryptoFrame.new(0_u64, client.finished)] of QUIC::Frame)
    connection.receive_datagram(finished, 100.milliseconds)
    datagrams(connection, 100.milliseconds).each { |datagram| client.open_datagram(datagram) }
    {client, connection}
  end

  # Returns the CONNECTION_CLOSE the client finds in *datagrams*.
  def self.connection_close_in(client : FakeClient, list_of_datagrams : Array(Bytes)) : QUIC::ConnectionCloseFrame
    list_of_datagrams.each do |datagram|
      client.open_datagram(datagram).each do |packet|
        packet.list_of_frames.each do |frame|
          return frame if frame.is_a?(QUIC::ConnectionCloseFrame)
        end
      end
    end
    raise "no CONNECTION_CLOSE was sent"
  end
end

module QUICSpec
  # The Retry of RFC 9001, Appendix A.4: the Destination Connection ID of
  # the client's first Initial (Appendix A.1), the Retry without its tag,
  # and the tag AES-128-GCM gives under the version 1 Retry key and nonce.
  RFC_9001_ORIGINAL_DESTINATION_CONNECTION_ID = hex("8394c8f03e515708")
  RFC_9001_RETRY_PACKET                       = hex("ff000000010008f067a5502a4262b5746f6b656e04a265ba2eff4d829058fb3f0f2496ba")
  RFC_9001_RETRY_INTEGRITY_TAG                = hex("04a265ba2eff4d829058fb3f0f2496ba")

  # Returns a 16-byte FNV-1a digest of *parts* under *key*, a deterministic
  # stand-in for a keyed PRF.
  def self.keyed_digest(key : UInt8, *list_of_parts : Bytes) : Bytes
    Bytes.new(16) do |index|
      hash = 0xcbf2_9ce4_8422_2325_u64 &+ index.to_u64 &* 0x9e37_79b9_u64 &+ key
      list_of_parts.each do |part|
        hash = (hash ^ part.size.to_u64) &* 0x0100_0000_01b3_u64
        part.each { |byte| hash = (hash ^ byte) &* 0x0100_0000_01b3_u64 }
      end
      (hash >> 29).to_u8!
    end
  end

  # A stand-in for Beryl's endpoint secrets, free of real cryptography.
  # Tokens are XORed with a keystream and carry a 16-byte digest tag, so a
  # changed byte or another key fails to open. The Retry Integrity Tag is
  # the recorded RFC 9001 Appendix A.4 tag for exactly that Retry (which
  # proves the packet layout byte for byte) and a keyed digest otherwise.
  class FakeEndpointSecrets < QUIC::EndpointSecrets
    getter key : UInt8
    getter list_of_retry_integrity_inputs = [] of {Bytes, Bytes}

    def initialize(@key : UInt8 = 0x5a_u8)
    end

    def retry_integrity_tag(original_destination_connection_id : Bytes, retry_packet_without_tag : Bytes) : Bytes
      @list_of_retry_integrity_inputs << {original_destination_connection_id.dup, retry_packet_without_tag.dup}
      rfc_packet_without_tag = RFC_9001_RETRY_PACKET[0, RFC_9001_RETRY_PACKET.size - 16]
      if original_destination_connection_id == RFC_9001_ORIGINAL_DESTINATION_CONNECTION_ID &&
         retry_packet_without_tag == rfc_packet_without_tag
        return RFC_9001_RETRY_INTEGRITY_TAG.dup
      end
      QUICSpec.keyed_digest(@key, "retry".to_slice, original_destination_connection_id, retry_packet_without_tag)
    end

    def seal_token(plaintext : Bytes) : Bytes
      sealed = Bytes.new(plaintext.size + 16)
      plaintext.each_with_index { |byte, index| sealed[index] = byte ^ keystream_byte(index) }
      sealed[plaintext.size, 16].copy_from(QUICSpec.keyed_digest(@key, "token".to_slice, plaintext))
      sealed
    end

    def open_token(token : Bytes) : Bytes?
      return nil if token.size < 16
      plaintext_bytesize = token.size - 16
      plaintext = Bytes.new(plaintext_bytesize) { |index| token[index] ^ keystream_byte(index) }
      return nil unless QUICSpec.keyed_digest(@key, "token".to_slice, plaintext) == token[plaintext_bytesize, 16]
      plaintext
    end

    def stateless_reset_token(connection_id : Bytes) : Bytes
      QUICSpec.keyed_digest(@key, "reset".to_slice, connection_id)
    end

    private def keystream_byte(index : Int32) : UInt8
      (@key.to_u32 &* 167 &+ index.to_u32 &* 29 &+ 11).to_u8!
    end
  end
end
