module Mica::QUIC
  # A set of byte offsets held as sorted, disjoint, non-touching half-open
  # ranges `{start, end}`. Streams keep their acknowledged bytes and the
  # bytes waiting to be sent again in one each.
  #
  # ```
  # set = Mica::QUIC::ByteRangeSet.new
  # set.add(0_u64, 10_u64)
  # set.add(10_u64, 20_u64)
  # set.subtract(5_u64, 8_u64)
  # set.list_of_ranges # => [{0, 5}, {8, 20}]
  # ```
  #
  # :nodoc:
  class ByteRangeSet
    getter list_of_ranges = [] of {UInt64, UInt64}

    def empty? : Bool
      @list_of_ranges.empty?
    end

    # Returns the first range, nil when the set is empty.
    def first? : {UInt64, UInt64}?
      @list_of_ranges.first?
    end

    # Adds the bytes from *start_offset* up to (not including) *end_offset*,
    # merging them with ranges they overlap or touch.
    def add(start_offset : UInt64, end_offset : UInt64) : Nil
      return if end_offset <= start_offset
      merged_start = start_offset
      merged_end = end_offset
      list_of_kept_ranges = [] of {UInt64, UInt64}
      insert_at = nil
      @list_of_ranges.each do |(range_start, range_end)|
        if range_end < merged_start
          list_of_kept_ranges << {range_start, range_end}
        elsif range_start > merged_end
          insert_at ||= list_of_kept_ranges.size
          list_of_kept_ranges << {range_start, range_end}
        else
          merged_start = {merged_start, range_start}.min
          merged_end = {merged_end, range_end}.max
        end
      end
      list_of_kept_ranges.insert(insert_at || list_of_kept_ranges.size, {merged_start, merged_end})
      @list_of_ranges = list_of_kept_ranges
    end

    # Removes the bytes from *start_offset* up to *end_offset*, keeping the
    # parts of ranges on either side.
    def subtract(start_offset : UInt64, end_offset : UInt64) : Nil
      return if end_offset <= start_offset
      list_of_kept_ranges = [] of {UInt64, UInt64}
      @list_of_ranges.each do |(range_start, range_end)|
        if range_end <= start_offset || range_start >= end_offset
          list_of_kept_ranges << {range_start, range_end}
          next
        end
        list_of_kept_ranges << {range_start, start_offset} if range_start < start_offset
        list_of_kept_ranges << {end_offset, range_end} if range_end > end_offset
      end
      @list_of_ranges = list_of_kept_ranges
    end

    # Returns true when every byte from *start_offset* up to *end_offset*
    # is in the set.
    def covers?(start_offset : UInt64, end_offset : UInt64) : Bool
      return true if end_offset <= start_offset
      @list_of_ranges.any? { |(range_start, range_end)| range_start <= start_offset && end_offset <= range_end }
    end

    # Returns the end of the range that starts at 0, or 0 when byte 0 is
    # not in the set: the length of the set's contiguous prefix.
    def contiguous_prefix_end : UInt64
      first_range = @list_of_ranges.first?
      return 0_u64 unless first_range && first_range[0] == 0
      first_range[1]
    end

    def clear : Nil
      @list_of_ranges.clear
    end
  end
end
