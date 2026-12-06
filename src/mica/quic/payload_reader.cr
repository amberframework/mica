module Mica::QUIC
  # Reads fields from a byte slice for the frame and transport parameter
  # codecs, raising `TransportError` with *error_code_for_bad_input* when a
  # field runs past the end (never an index error). `frame_type` is the
  # frame being read, reported in the error.
  #
  # :nodoc:
  class PayloadReader
    getter position : Int32 = 0
    property frame_type : UInt64 = 0_u64

    def initialize(@bytes : Bytes, @error_code_for_bad_input : TransportErrorCode)
    end

    def remaining_bytesize : Int32
      @bytes.size - @position
    end

    def at_end? : Bool
      @position >= @bytes.size
    end

    def peek_byte : UInt8
      fail("truncated field") if at_end?
      @bytes[@position]
    end

    def read_byte : UInt8
      fail("truncated field") if at_end?
      byte = @bytes[@position]
      @position += 1
      byte
    end

    def read_variable_length_integer : UInt64
      fail("truncated variable-length integer") if at_end?
      bytesize = VariableLengthInteger.bytesize_from_first_byte(@bytes[@position])
      fail("truncated variable-length integer") if remaining_bytesize < bytesize
      value = (@bytes[@position] & 0x3f_u8).to_u64
      (1...bytesize).each { |index| value = (value << 8) | @bytes[@position + index] }
      @position += bytesize
      value
    end

    # Reads a variable-length integer that counts bytes of what follows, and
    # checks that that many bytes remain.
    def read_length : Int32
      length = read_variable_length_integer
      fail("length #{length} runs past the end") if length > remaining_bytesize
      length.to_i32
    end

    def read_bytes(count : Int32) : Bytes
      fail("truncated field") if count < 0 || count > remaining_bytesize
      slice = @bytes[@position, count]
      @position += count
      slice
    end

    def read_rest : Bytes
      read_bytes(remaining_bytesize)
    end

    def fail(detail : String) : NoReturn
      raise TransportError.new(detail, @error_code_for_bad_input, @frame_type)
    end
  end
end
