module Mica::QUIC
  # Packet number encoding and decoding (RFC 9000, section 17.1, with the
  # algorithms of Appendix A.2 and A.3). A packet carries only the low 1 to
  # 4 bytes of its packet number; the receiver restores the rest from the
  # largest packet number it has received in the same space.
  module PacketNumber
    # The largest packet number (2^62 - 1).
    LARGEST = MAXIMUM_VARIABLE_LENGTH_INTEGER

    # Returns how many bytes to send *full_packet_number* in, given the
    # largest packet number the peer acknowledged in the same space (nil
    # when it acknowledged none), so the peer can decode it (Appendix A.2).
    def self.bytesize_to_send(full_packet_number : UInt64, largest_acknowledged : UInt64?) : Int32
      unacknowledged_range = if acknowledged = largest_acknowledged
                               full_packet_number - acknowledged
                             else
                               full_packet_number + 1
                             end
      # The fewest bytes whose window is at least twice the unacknowledged
      # range: 2^(8 * bytesize - 1) >= the range.
      (1..4).find { |bytesize| (1_u64 << (8 * bytesize - 1)) >= unacknowledged_range } || 4
    end

    # Writes the low *bytesize* bytes of *full_packet_number*, big-endian.
    def self.write(io : IO, full_packet_number : UInt64, bytesize : Int32) : Nil
      (bytesize - 1).downto(0) { |index| io.write_byte((full_packet_number >> (index * 8)).to_u8!) }
    end

    # Reads a truncated packet number of `bytes.size` bytes.
    def self.read_truncated(bytes : Bytes) : UInt64
      bytes.reduce(0_u64) { |value, byte| (value << 8) | byte }
    end

    # Restores the full packet number from *truncated_packet_number* of
    # *bytesize* bytes and the largest packet number received in its space
    # (nil when none was), per Appendix A.3.
    def self.decode(truncated_packet_number : UInt64, bytesize : Int32, largest_received : UInt64?) : UInt64
      expected = largest_received ? largest_received.to_i64 + 1 : 0_i64
      window = 1_i64 << (bytesize * 8)
      half_window = window // 2
      mask = window - 1
      candidate = (expected & ~mask) | truncated_packet_number.to_i64
      if candidate <= expected - half_window && candidate < (1_i64 << 62) - window
        (candidate + window).to_u64
      elsif candidate > expected + half_window && candidate >= window
        (candidate - window).to_u64
      else
        candidate.to_u64
      end
    end
  end
end
