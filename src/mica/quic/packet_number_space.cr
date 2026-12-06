module Mica::QUIC
  # The state of one packet number space (RFC 9000, section 12.3): its keys,
  # the packet numbers received and waiting to be acknowledged, the CRYPTO
  # stream in each direction, and the CRYPTO ranges waiting to be sent
  # again. The packets sent and not yet acknowledged are `LossDetection`'s.
  #
  # :nodoc:
  class PacketNumberSpace
    getter level : EncryptionLevel
    getter read_protector : PacketProtector?
    getter write_protector : PacketProtector?
    getter? discarded : Bool = false
    getter crypto_stream_reassembly : CryptoStreamReassembly
    getter largest_received_packet_number : UInt64?
    getter? acknowledgment_pending : Bool = false
    getter next_packet_number : UInt64 = 0_u64
    getter largest_acknowledged_by_peer : UInt64?
    # True when a PTO asked for a probe in this space and nothing else
    # ack-eliciting waits to be sent: the next packet carries a PING.
    property? has_a_probe_ping_waiting : Bool = false

    def initialize(@level : EncryptionLevel, *, max_crypto_buffer_bytes : Int32, @max_ack_ranges : Int32)
      @crypto_stream_reassembly = CryptoStreamReassembly.new(max_crypto_buffer_bytes)
      # Received packet numbers as {smallest, largest}, largest range first.
      @list_of_received_ranges = [] of {UInt64, UInt64}
      # Packet numbers below this were forgotten when the range list was
      # full; a packet that old is treated as a duplicate.
      @smallest_tracked_packet_number = 0_u64
      @time_largest_was_received = Time::Span.zero
      @crypto_send_buffer = IO::Memory.new
      @crypto_bytes_sent_once = 0_u64
      @list_of_crypto_ranges_to_resend = [] of {UInt64, Int32}
    end

    def install(read_protector : PacketProtector, write_protector : PacketProtector) : Nil
      return if @discarded
      @read_protector = read_protector
      @write_protector = write_protector
    end

    # Drops the keys and everything waiting to be sent or acknowledged
    # (RFC 9001, section 4.9).
    def discard : Nil
      @discarded = true
      @read_protector = nil
      @write_protector = nil
      @acknowledgment_pending = false
      @list_of_crypto_ranges_to_resend.clear
      @crypto_bytes_sent_once = @crypto_send_buffer.size.to_u64
      @has_a_probe_ping_waiting = false
    end

    # Returns true when *packet_number* was received before (or is older
    # than anything still tracked).
    def already_received?(packet_number : UInt64) : Bool
      return true if packet_number < @smallest_tracked_packet_number
      @list_of_received_ranges.any? { |(smallest, largest)| smallest <= packet_number <= largest }
    end

    def record_received(packet_number : UInt64, now : Time::Span, ack_eliciting : Bool) : Nil
      largest_so_far = @largest_received_packet_number
      if largest_so_far.nil? || packet_number > largest_so_far
        @largest_received_packet_number = packet_number
        @time_largest_was_received = now
      end
      @acknowledgment_pending = true if ack_eliciting
      insert_received(packet_number)
    end

    private def insert_received(packet_number : UInt64) : Nil
      index = @list_of_received_ranges.index { |(smallest, _)| smallest <= packet_number } || @list_of_received_ranges.size
      @list_of_received_ranges.insert(index, {packet_number, packet_number})
      # Merge with the neighbor above (index - 1) and below (index + 1).
      if index > 0 && @list_of_received_ranges[index - 1][0] == packet_number + 1
        above = @list_of_received_ranges.delete_at(index - 1)
        index -= 1
        @list_of_received_ranges[index] = {packet_number, above[1]}
      end
      if index + 1 < @list_of_received_ranges.size && @list_of_received_ranges[index + 1][1] + 1 == packet_number
        below = @list_of_received_ranges.delete_at(index + 1)
        @list_of_received_ranges[index] = {below[0], @list_of_received_ranges[index][1]}
      end
      while @list_of_received_ranges.size > @max_ack_ranges
        forgotten = @list_of_received_ranges.pop
        @smallest_tracked_packet_number = forgotten[1] + 1
      end
    end

    # Returns an ACK frame for the packets received, its delay measured from
    # the arrival of the largest one, and clears the pending flag.
    def take_ack_frame(now : Time::Span, ack_delay_exponent : Int32) : AckFrame?
      return nil if @list_of_received_ranges.empty?
      @acknowledgment_pending = false
      delay_microseconds = Math.max((now - @time_largest_was_received).total_microseconds, 0.0).to_u64
      AckFrame.from_list_of_packet_number_ranges(@list_of_received_ranges, delay_microseconds >> ack_delay_exponent)
    end

    def queue_crypto_data(crypto_data : Bytes) : Nil
      @crypto_send_buffer.write(crypto_data) unless @discarded
    end

    def has_crypto_data_to_send? : Bool
      !@list_of_crypto_ranges_to_resend.empty? || @crypto_bytes_sent_once < @crypto_send_buffer.size
    end

    # Returns the next CRYPTO frame to send, at most *max_frame_bytesize*
    # bytes long, data waiting to be resent first; nil when nothing waits or
    # no data fits.
    def take_crypto_frame(max_frame_bytesize : Int32) : CryptoFrame?
      if range = @list_of_crypto_ranges_to_resend.first?
        offset, length = range
        chunk_bytesize = crypto_chunk_bytesize(offset, length, max_frame_bytesize)
        return nil if chunk_bytesize < 1
        if chunk_bytesize == length
          @list_of_crypto_ranges_to_resend.shift
        else
          @list_of_crypto_ranges_to_resend[0] = {offset + chunk_bytesize, length - chunk_bytesize}
        end
        return CryptoFrame.new(offset, @crypto_send_buffer.to_slice[offset.to_i32, chunk_bytesize])
      end
      offset = @crypto_bytes_sent_once
      unsent_bytesize = (@crypto_send_buffer.size - offset).to_i32
      return nil if unsent_bytesize < 1
      chunk_bytesize = crypto_chunk_bytesize(offset, unsent_bytesize, max_frame_bytesize)
      return nil if chunk_bytesize < 1
      @crypto_bytes_sent_once += chunk_bytesize
      CryptoFrame.new(offset, @crypto_send_buffer.to_slice[offset.to_i32, chunk_bytesize])
    end

    private def crypto_chunk_bytesize(offset : UInt64, length : Int32, max_frame_bytesize : Int32) : Int32
      chunk_bytesize = Math.min(length, max_frame_bytesize - CryptoFrame.overhead_bytesize(offset, length))
      # A shorter chunk can have a shorter Length field; the frame then fits
      # with room to spare, never over.
      Math.max(chunk_bytesize, 0)
    end

    # Moves to the packet number after *packet_number*, which was just
    # sent.
    def record_sent(packet_number : UInt64) : Nil
      @next_packet_number = packet_number + 1
    end

    # Checks *ack_frame* and records its largest acknowledged packet
    # number, which later packet numbers are encoded against. Raises `TransportError`
    # (PROTOCOL_VIOLATION) when it acknowledges a packet number never sent
    # (RFC 9000, section 13.1).
    def process_ack_frame(ack_frame : AckFrame) : Nil
      if ack_frame.largest_acknowledged >= @next_packet_number
        raise TransportError.new("ACK of packet #{ack_frame.largest_acknowledged}, which was never sent",
          TransportErrorCode::ProtocolViolation, ack_frame.frame_type)
      end
      largest_so_far = @largest_acknowledged_by_peer
      if largest_so_far.nil? || ack_frame.largest_acknowledged > largest_so_far
        @largest_acknowledged_by_peer = ack_frame.largest_acknowledged
      end
    end

    # Queues a CRYPTO range sent in a packet that was lost (or that a PTO
    # probes) to go out again in a new CRYPTO frame (RFC 9000, section
    # 13.3). Overlapping and touching ranges merge, so data queued twice
    # goes out once.
    def queue_crypto_range_to_resend(offset : UInt64, length : Int32) : Nil
      return if @discarded || length < 1
      @list_of_crypto_ranges_to_resend << {offset, length}
      @list_of_crypto_ranges_to_resend.sort_by!(&.[0])
      list_of_merged_ranges = [] of {UInt64, Int32}
      @list_of_crypto_ranges_to_resend.each do |(range_offset, range_length)|
        previous = list_of_merged_ranges.last?
        if previous && range_offset <= previous[0] + previous[1]
          merged_end = {previous[0] + previous[1], range_offset + range_length}.max
          list_of_merged_ranges[-1] = {previous[0], (merged_end - previous[0]).to_i32}
        else
          list_of_merged_ranges << {range_offset, range_length}
        end
      end
      @list_of_crypto_ranges_to_resend = list_of_merged_ranges
    end

    # Takes a CRYPTO range the peer acknowledged out of the ranges waiting
    # to be resent, so a range a probe queued is not sent after the
    # original arrived.
    def forget_acknowledged_crypto_range(offset : UInt64, length : Int32) : Nil
      acknowledged_end = offset + length
      list_of_remaining_ranges = [] of {UInt64, Int32}
      @list_of_crypto_ranges_to_resend.each do |(range_offset, range_length)|
        range_end = range_offset + range_length
        if range_end <= offset || range_offset >= acknowledged_end
          list_of_remaining_ranges << {range_offset, range_length}
          next
        end
        list_of_remaining_ranges << {range_offset, (offset - range_offset).to_i32} if range_offset < offset
        list_of_remaining_ranges << {acknowledged_end, (range_end - acknowledged_end).to_i32} if range_end > acknowledged_end
      end
      @list_of_crypto_ranges_to_resend = list_of_remaining_ranges
    end

    # Returns true when CRYPTO data sent once is waiting to be sent again.
    def has_crypto_data_to_resend? : Bool
      !@list_of_crypto_ranges_to_resend.empty?
    end
  end
end
