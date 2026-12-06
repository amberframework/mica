module Mica::QUIC
  # The packet types of RFC 9000, section 17. `UnsupportedVersion` is a
  # long header packet of a version other than 1: only its version and
  # connection IDs can be read (RFC 8999), which is what an endpoint needs to
  # answer it with Version Negotiation.
  enum PacketType
    Initial
    ZeroRtt
    Handshake
    Retry
    VersionNegotiation
    OneRtt
    UnsupportedVersion

    # Returns the two type bits of a version 1 long header packet.
    def long_header_type_bits : UInt8
      case self
      when Initial   then 0x00_u8
      when ZeroRtt   then 0x01_u8
      when Handshake then 0x02_u8
      when Retry     then 0x03_u8
      else                raise ArgumentError.new("#{self} has no long header type bits")
      end
    end

    # Returns true for the packet types that carry a packet number and a
    # protected payload of frames.
    def carries_frames? : Bool
      initial? || zero_rtt? || handshake? || one_rtt?
    end

    # Returns the encryption level whose keys protect this packet type, nil
    # for the types that carry no frames. 0-RTT has no level of its own
    # here: Mica does not accept early data.
    def encryption_level : EncryptionLevel?
      case self
      when Initial   then EncryptionLevel::Initial
      when Handshake then EncryptionLevel::Handshake
      when OneRtt    then EncryptionLevel::Application
      end
    end
  end
end
