module Mica::QUIC
  # The header of one QUIC packet (RFC 9000, section 17): long headers
  # (Initial, 0-RTT, Handshake, Retry), Version Negotiation and the short
  # header of 1-RTT packets.
  #
  # `first_byte` is the byte as read or as it will be written. On a parsed
  # packet whose payload is protected its low bits are still under header
  # protection; `ServerConnection` replaces it with `with_first_byte` once
  # the mask is removed, and only then are `packet_number_bytesize`,
  # `reserved_bits`, `spin_bit?` and `key_phase?` meaningful.
  #
  # `write` serializes everything before the packet number, and a parsed
  # header serializes back to the same bytes when its Length field used the
  # shortest encoding.
  struct PacketHeader
    getter packet_type : PacketType
    getter first_byte : UInt8
    # 0 for Version Negotiation and for short headers, which carry none.
    getter version : UInt32
    getter destination_connection_id : Bytes
    # Empty in a short header.
    getter source_connection_id : Bytes
    # The token of an Initial packet (often empty) or of a Retry packet.
    getter token : Bytes
    # The 16-byte Retry Integrity Tag of a Retry packet (RFC 9001, section
    # 5.8), empty for every other type.
    getter retry_integrity_tag : Bytes
    # The versions a Version Negotiation packet lists.
    getter list_of_supported_versions : Array(UInt32)
    # The Length field of an Initial, 0-RTT or Handshake packet: the bytes of
    # the packet number and the protected payload. 0 for the other types.
    getter length : UInt64

    def initialize(*, @packet_type : PacketType, @first_byte : UInt8, @version : UInt32 = VERSION_1,
                   @destination_connection_id : Bytes, @source_connection_id : Bytes = Bytes.empty,
                   @token : Bytes = Bytes.empty, @retry_integrity_tag : Bytes = Bytes.empty,
                   @list_of_supported_versions : Array(UInt32) = [] of UInt32, @length : UInt64 = 0_u64)
    end

    # Returns an Initial, 0-RTT or Handshake header with its reserved bits
    # clear. *length* counts the packet number and the protected payload.
    def self.long(packet_type : PacketType, *, destination_connection_id : Bytes, source_connection_id : Bytes,
                  packet_number_bytesize : Int32, length : UInt64, token : Bytes = Bytes.empty) : self
      unless packet_type.initial? || packet_type.zero_rtt? || packet_type.handshake?
        raise ArgumentError.new("#{packet_type} is not a long header type with a packet number")
      end
      check_packet_number_bytesize(packet_number_bytesize)
      first_byte = 0xc0_u8 | (packet_type.long_header_type_bits << 4) | (packet_number_bytesize - 1).to_u8
      new(packet_type: packet_type, first_byte: first_byte, destination_connection_id: destination_connection_id,
        source_connection_id: source_connection_id, token: token, length: length)
    end

    # Returns a Retry header (RFC 9000, section 17.2.5); *retry_integrity_tag*
    # is computed by the caller's crypto (RFC 9001, section 5.8).
    def self.retry(*, destination_connection_id : Bytes, source_connection_id : Bytes, token : Bytes,
                   retry_integrity_tag : Bytes) : self
      raise ArgumentError.new("a Retry Integrity Tag is 16 bytes") unless retry_integrity_tag.size == 16
      new(packet_type: PacketType::Retry, first_byte: 0xf0_u8, destination_connection_id: destination_connection_id,
        source_connection_id: source_connection_id, token: token, retry_integrity_tag: retry_integrity_tag)
    end

    # Returns a Version Negotiation header (RFC 9000, section 17.2.1).
    # *unused_bits* fills the seven bits after the header form bit.
    def self.version_negotiation(*, destination_connection_id : Bytes, source_connection_id : Bytes,
                                 list_of_supported_versions : Array(UInt32), unused_bits : UInt8 = 0x40_u8) : self
      new(packet_type: PacketType::VersionNegotiation, first_byte: 0x80_u8 | (unused_bits & 0x7f_u8), version: 0_u32,
        destination_connection_id: destination_connection_id, source_connection_id: source_connection_id,
        list_of_supported_versions: list_of_supported_versions)
    end

    # Returns a 1-RTT short header (RFC 9000, section 17.3.1) with its
    # reserved bits clear.
    def self.short(*, destination_connection_id : Bytes, packet_number_bytesize : Int32, spin_bit : Bool = false,
                   key_phase : Bool = false) : self
      check_packet_number_bytesize(packet_number_bytesize)
      first_byte = 0x40_u8 | (packet_number_bytesize - 1).to_u8
      first_byte |= 0x20_u8 if spin_bit
      first_byte |= 0x04_u8 if key_phase
      new(packet_type: PacketType::OneRtt, first_byte: first_byte, version: 0_u32,
        destination_connection_id: destination_connection_id)
    end

    private def self.check_packet_number_bytesize(packet_number_bytesize : Int32) : Nil
      unless 1 <= packet_number_bytesize <= 4
        raise ArgumentError.new("a packet number takes 1 to 4 bytes, not #{packet_number_bytesize}")
      end
    end

    # Returns a copy with *first_byte*, used once header protection is
    # removed.
    def with_first_byte(first_byte : UInt8) : self
      PacketHeader.new(packet_type: @packet_type, first_byte: first_byte, version: @version,
        destination_connection_id: @destination_connection_id, source_connection_id: @source_connection_id,
        token: @token, retry_integrity_tag: @retry_integrity_tag,
        list_of_supported_versions: @list_of_supported_versions, length: @length)
    end

    # Returns true for the long header form (every type but 1-RTT).
    def long_header? : Bool
      @first_byte.bit(7) == 1
    end

    # Returns the bytes of the packet number, from the (unprotected) first
    # byte.
    def packet_number_bytesize : Int32
      (@first_byte & 0x03_u8).to_i32 + 1
    end

    # Returns the reserved bits (two bits in either form), which must be 0
    # once header protection is removed.
    def reserved_bits : UInt8
      long_header? ? (@first_byte & 0x0c_u8) >> 2 : (@first_byte & 0x18_u8) >> 3
    end

    # Returns the latency spin bit of a short header.
    def spin_bit? : Bool
      !long_header? && @first_byte.bit(5) == 1
    end

    # Returns the key phase bit of a short header.
    def key_phase? : Bool
      !long_header? && @first_byte.bit(2) == 1
    end

    # Writes the header up to the packet number. A Length field is written
    # in *length_field_bytesize* bytes when given, else in the fewest.
    def write(io : IO, length_field_bytesize : Int32? = nil) : Nil
      io.write_byte(@first_byte)
      if @packet_type.one_rtt?
        io.write(@destination_connection_id)
        return
      end
      io.write_bytes(@version, IO::ByteFormat::BigEndian)
      io.write_byte(@destination_connection_id.size.to_u8)
      io.write(@destination_connection_id)
      io.write_byte(@source_connection_id.size.to_u8)
      io.write(@source_connection_id)
      case @packet_type
      when .version_negotiation?
        @list_of_supported_versions.each { |supported_version| io.write_bytes(supported_version, IO::ByteFormat::BigEndian) }
      when .retry?
        io.write(@token)
        io.write(@retry_integrity_tag)
      when .unsupported_version?
        # Only the invariant fields are known.
      else
        if @packet_type.initial?
          VariableLengthInteger.write(io, @token.size.to_u64)
          io.write(@token)
        end
        if field_bytesize = length_field_bytesize
          VariableLengthInteger.write(io, @length, field_bytesize)
        else
          VariableLengthInteger.write(io, @length)
        end
      end
    end

    # Returns the header up to the packet number.
    def to_slice(length_field_bytesize : Int32? = nil) : Bytes
      io = IO::Memory.new
      write(io, length_field_bytesize)
      io.to_slice
    end

    # Parses the packet that starts *datagram*. *short_header_connection_id_bytesize*
    # is the length of the connection IDs this endpoint issued, which a short
    # header does not state. Raises `MalformedPacketError` when the packet
    # cannot be read (it is then discarded).
    def self.parse(datagram : Bytes, *, short_header_connection_id_bytesize : Int32) : ParsedPacket
      HeaderReader.new(datagram).read_packet(short_header_connection_id_bytesize)
    end

    # Parses every packet coalesced into *datagram* (RFC 9000, section
    # 12.2), in order. A packet whose Destination Connection ID differs from
    # the first packet's is skipped. Parsing stops at a packet that cannot
    # be read and after a packet that has no Length field (it runs to the
    # end of the datagram); whatever follows is discarded.
    def self.parse_list_of_coalesced_packets(datagram : Bytes, *, short_header_connection_id_bytesize : Int32) : Array(ParsedPacket)
      list_of_packets = [] of ParsedPacket
      first_destination_connection_id = nil
      offset = 0
      while offset < datagram.size
        packet = begin
          parse(datagram[offset..], short_header_connection_id_bytesize: short_header_connection_id_bytesize)
        rescue MalformedPacketError
          nil
        end
        break unless packet
        first_destination_connection_id ||= packet.header.destination_connection_id
        if packet.header.destination_connection_id == first_destination_connection_id
          list_of_packets << packet
        end
        break unless packet.header.packet_type.initial? || packet.header.packet_type.zero_rtt? ||
                     packet.header.packet_type.handshake?
        offset += packet.bytesize
      end
      list_of_packets
    end

    # :nodoc:
    class HeaderReader
      def initialize(@bytes : Bytes)
        @position = 0
      end

      def read_packet(short_header_connection_id_bytesize : Int32) : ParsedPacket
        first_byte = read_byte
        if first_byte.bit(7) == 0
          read_short_header(first_byte, short_header_connection_id_bytesize)
        else
          read_long_header(first_byte)
        end
      end

      private def read_short_header(first_byte : UInt8, connection_id_bytesize : Int32) : ParsedPacket
        fail("the fixed bit is 0") if first_byte.bit(6) == 0
        destination_connection_id = read_bytes(connection_id_bytesize)
        header = PacketHeader.new(packet_type: PacketType::OneRtt, first_byte: first_byte, version: 0_u32,
          destination_connection_id: destination_connection_id)
        ParsedPacket.new(header, @position, @bytes.size, @bytes)
      end

      private def read_long_header(first_byte : UInt8) : ParsedPacket
        version = read_bytes(4)
        version_number = IO::ByteFormat::BigEndian.decode(UInt32, version)
        largest_connection_id = version_number == VERSION_1 ? MAXIMUM_CONNECTION_ID_BYTESIZE : 255
        destination_connection_id = read_connection_id(largest_connection_id)
        source_connection_id = read_connection_id(largest_connection_id)
        return read_version_negotiation(first_byte, destination_connection_id, source_connection_id) if version_number == 0
        if version_number != VERSION_1
          header = PacketHeader.new(packet_type: PacketType::UnsupportedVersion, first_byte: first_byte,
            version: version_number, destination_connection_id: destination_connection_id,
            source_connection_id: source_connection_id)
          return ParsedPacket.new(header, @bytes.size, @bytes.size, @bytes)
        end
        fail("the fixed bit is 0") if first_byte.bit(6) == 0
        packet_type = {PacketType::Initial, PacketType::ZeroRtt, PacketType::Handshake, PacketType::Retry}[(first_byte >> 4) & 0x03]
        if packet_type.retry?
          fail("a Retry packet is shorter than its integrity tag") if remaining_bytesize < 16
          token = read_bytes(remaining_bytesize - 16)
          header = PacketHeader.new(packet_type: packet_type, first_byte: first_byte,
            destination_connection_id: destination_connection_id, source_connection_id: source_connection_id,
            token: token, retry_integrity_tag: read_bytes(16))
          return ParsedPacket.new(header, @bytes.size, @bytes.size, @bytes)
        end
        token = packet_type.initial? ? read_bytes(read_length_as_int32) : Bytes.empty
        length = read_variable_length_integer
        fail("the Length field #{length} runs past the datagram") if length > remaining_bytesize
        fail("the Length field is 0") if length == 0
        header = PacketHeader.new(packet_type: packet_type, first_byte: first_byte,
          destination_connection_id: destination_connection_id, source_connection_id: source_connection_id,
          token: token, length: length)
        bytesize = @position + length.to_i32
        ParsedPacket.new(header, @position, bytesize, @bytes[0, bytesize])
      end

      private def read_version_negotiation(first_byte : UInt8, destination_connection_id : Bytes,
                                           source_connection_id : Bytes) : ParsedPacket
        fail("Version Negotiation lists no versions") if remaining_bytesize == 0
        fail("Version Negotiation's version list is not a multiple of 4 bytes") unless remaining_bytesize % 4 == 0
        list_of_supported_versions = Array(UInt32).new(remaining_bytesize // 4) do
          IO::ByteFormat::BigEndian.decode(UInt32, read_bytes(4))
        end
        header = PacketHeader.new(packet_type: PacketType::VersionNegotiation, first_byte: first_byte, version: 0_u32,
          destination_connection_id: destination_connection_id, source_connection_id: source_connection_id,
          list_of_supported_versions: list_of_supported_versions)
        ParsedPacket.new(header, @bytes.size, @bytes.size, @bytes)
      end

      private def read_connection_id(largest_bytesize : Int32) : Bytes
        bytesize = read_byte.to_i32
        fail("a connection ID of #{bytesize} bytes is longer than #{largest_bytesize}") if bytesize > largest_bytesize
        read_bytes(bytesize)
      end

      private def read_length_as_int32 : Int32
        length = read_variable_length_integer
        fail("a length runs past the datagram") if length > remaining_bytesize
        length.to_i32
      end

      private def read_variable_length_integer : UInt64
        fail("the header is cut short") if remaining_bytesize < 1
        bytesize = VariableLengthInteger.bytesize_from_first_byte(@bytes[@position])
        value, _ = VariableLengthInteger.decode(read_bytes(bytesize))
        value
      end

      private def remaining_bytesize : Int32
        @bytes.size - @position
      end

      private def read_byte : UInt8
        read_bytes(1)[0]
      end

      private def read_bytes(count : Int32) : Bytes
        fail("the header is cut short") if count > remaining_bytesize
        slice = @bytes[@position, count]
        @position += count
        slice
      end

      private def fail(detail : String) : NoReturn
        raise MalformedPacketError.new(detail)
      end
    end
  end

  # One packet found in a datagram: its header, the offset of its packet
  # number from the start of the packet (where header protection removal
  # starts; equal to `bytesize` for Retry, Version Negotiation and
  # unsupported versions, which carry none), its total length, and its
  # bytes (`bytes.size == bytesize`).
  record ParsedPacket, header : PacketHeader, packet_number_offset : Int32, bytesize : Int32, bytes : Bytes
end
