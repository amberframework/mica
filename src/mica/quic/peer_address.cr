module Mica::QUIC
  # The UDP address of a peer as Mica sees it: the IP address bytes (4 for
  # IPv4, 16 for IPv6) and the port. Mica holds no socket types; the
  # caller converts its own address to and from this value.
  #
  # ```
  # peer_address = Mica::QUIC::PeerAddress.new(Bytes[192, 0, 2, 1], 4433_u16)
  # peer_address.ip_address_bytes.size # => 4
  # ```
  struct PeerAddress
    getter ip_address_bytes : Bytes
    getter port : UInt16

    # Raises `ArgumentError` unless *ip_address_bytes* holds 4 or 16 bytes.
    def initialize(ip_address_bytes : Bytes, @port : UInt16)
      unless ip_address_bytes.size == 4 || ip_address_bytes.size == 16
        raise ArgumentError.new("an IP address is 4 or 16 bytes, not #{ip_address_bytes.size}")
      end
      @ip_address_bytes = ip_address_bytes.dup
    end

    def ==(other : PeerAddress) : Bool
      @port == other.port && @ip_address_bytes == other.ip_address_bytes
    end

    def hash(hasher)
      hasher = @ip_address_bytes.hash(hasher)
      @port.hash(hasher)
    end

    def to_s(io : IO) : Nil
      if @ip_address_bytes.size == 4
        @ip_address_bytes.join(io, '.')
        io << ':' << @port
      else
        io << '['
        @ip_address_bytes.each_slice(2).with_index do |pair, index|
          io << ':' if index > 0
          io << ((pair[0].to_u16 << 8) | pair[1]).to_s(16)
        end
        io << "]:" << @port
      end
    end
  end
end
