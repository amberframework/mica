module Mica::QUIC
  # Puts the CRYPTO frames of one encryption level back in order (RFC 9000,
  # section 7.5) and hands the handshake the bytes that became contiguous.
  # It holds at most *max_buffered_bytes* past the next byte the handshake
  # needs; a frame that ends beyond that raises `TransportError` with
  # CRYPTO_BUFFER_EXCEEDED. Bytes already delivered are ignored when they
  # arrive again.
  #
  # :nodoc:
  class CryptoStreamReassembly
    getter delivered_offset : UInt64 = 0_u64

    def initialize(@max_buffered_bytes : Int32)
      @buffered_bytes = Bytes.empty
      @received_flags = Bytes.empty
      @buffered_count = 0
    end

    # Takes *crypto_data* at *offset* and yields each run of bytes that is
    # now contiguous with what was delivered before.
    def receive(offset : UInt64, crypto_data : Bytes, & : Bytes ->) : Nil
      end_offset = offset + crypto_data.size
      return if end_offset <= @delivered_offset
      if end_offset > @delivered_offset + @max_buffered_bytes
        raise TransportError.new("CRYPTO data ends #{end_offset - @delivered_offset} bytes ahead of the handshake",
          TransportErrorCode::CryptoBufferExceeded, 0x06_u64)
      end
      start_offset = Math.max(offset, @delivered_offset)
      new_bytes = crypto_data[(start_offset - offset).to_i32..]
      if start_offset == @delivered_offset && @buffered_count == 0
        @delivered_offset += new_bytes.size
        yield new_bytes
        return
      end
      store(start_offset - @delivered_offset, new_bytes)
      deliver_contiguous_prefix { |bytes| yield bytes }
    end

    private def store(window_offset : UInt64, new_bytes : Bytes) : Nil
      if @buffered_bytes.empty?
        @buffered_bytes = Bytes.new(@max_buffered_bytes)
        @received_flags = Bytes.new(@max_buffered_bytes)
      end
      position = window_offset.to_i32
      @buffered_bytes[position, new_bytes.size].copy_from(new_bytes)
      new_bytes.size.times do |index|
        next if @received_flags[position + index] == 1
        @received_flags[position + index] = 1_u8
        @buffered_count += 1
      end
    end

    private def deliver_contiguous_prefix(& : Bytes ->) : Nil
      contiguous_bytesize = @received_flags.index(0_u8) || @received_flags.size
      return if contiguous_bytesize == 0
      yield @buffered_bytes[0, contiguous_bytesize].dup
      @delivered_offset += contiguous_bytesize
      @buffered_count -= contiguous_bytesize
      remaining = @received_flags.size - contiguous_bytesize
      @buffered_bytes.move_from(@buffered_bytes[contiguous_bytesize, remaining])
      @received_flags.move_from(@received_flags[contiguous_bytesize, remaining])
      @received_flags[remaining, contiguous_bytesize].fill(0_u8)
    end
  end
end
