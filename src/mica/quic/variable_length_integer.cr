module Mica::QUIC
  # Variable-length integers (RFC 9000, section 16): the two high bits of
  # the first byte give the length (1, 2, 4 or 8 bytes) and the rest holds
  # the value, big-endian, up to 2^62 - 1.
  #
  # ```
  # Mica::QUIC::VariableLengthInteger.encode(15_293)            # => Bytes[0x7b, 0xbd]
  # Mica::QUIC::VariableLengthInteger.decode(Bytes[0x7b, 0xbd]) # => {15_293, 2}
  # ```
  module VariableLengthInteger
    # Returns the bytes the shortest encoding of *value* takes.
    def self.bytesize_of(value : UInt64) : Int32
      raise ArgumentError.new("#{value} is larger than 2^62 - 1") if value > MAXIMUM_VARIABLE_LENGTH_INTEGER
      if value < 0x40
        1
      elsif value < 0x4000
        2
      elsif value < 0x4000_0000
        4
      else
        8
      end
    end

    # Returns the length of an encoding from its first byte.
    def self.bytesize_from_first_byte(first_byte : UInt8) : Int32
      1 << (first_byte >> 6)
    end

    # Writes *value* in its shortest encoding, or in *bytesize* bytes when
    # given (1, 2, 4 or 8, and large enough for the value).
    def self.write(io : IO, value : UInt64, bytesize : Int32 = bytesize_of(value)) : Nil
      unless bytesize.in?(1, 2, 4, 8) && bytesize >= bytesize_of(value)
        raise ArgumentError.new("#{value} does not fit a #{bytesize}-byte variable-length integer")
      end
      length_bits = bytesize.trailing_zeros_count.to_u64
      encoded = value | (length_bits << (bytesize * 8 - 2))
      (bytesize - 1).downto(0) { |index| io.write_byte((encoded >> (index * 8)).to_u8!) }
    end

    # Returns the shortest encoding of *value*.
    def self.encode(value : UInt64) : Bytes
      io = IO::Memory.new(8)
      write(io, value)
      io.to_slice
    end

    # Decodes the integer at the start of *bytes* and returns it with the
    # number of bytes it took. Raises `TransportError` (FRAME_ENCODING_ERROR)
    # when *bytes* ends first.
    def self.decode(bytes : Bytes) : {UInt64, Int32}
      reader = PayloadReader.new(bytes, TransportErrorCode::FrameEncodingError)
      value = reader.read_variable_length_integer
      {value, reader.position}
    end
  end
end
