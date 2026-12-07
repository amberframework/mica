module Mica::HPACK
  # Decodes the header blocks one peer sends on one connection, in order,
  # keeping the dynamic table they share.
  #
  # ```
  # decoder = Mica::HPACK::Decoder.new(limits: Mica::HPACK::DecodeLimits::PUBLIC_SERVER)
  # decoder.decode(Bytes[0x82]) # => [Mica::HPACK::Header(@name=":method", @value="GET", @never_indexed=false)]
  # ```
  #
  # Any `DecodingError` leaves the table out of step with the peer's, and
  # the decoder then raises `DecodingError` for every later block.
  #
  # WARNING: A decoder is not concurrency-safe; one fiber owns it.
  class Decoder
    # How many literal fields not added to a table (`#recent_literal`) the
    # decoder keeps, and the largest `Header#size` (name, value and
    # `ENTRY_OVERHEAD`) it keeps one for.
    RECENT_LITERAL_COUNT     =   8
    RECENT_LITERAL_MAX_BYTES = 256

    # The largest Huffman scratch buffer a decoder keeps between strings.
    HUFFMAN_SCRATCH_MAX_BYTES = 4_096

    # The limits this decoder enforces.
    getter limits : DecodeLimits

    # The maximum table size the decoder has advertised and the peer has
    # acknowledged (SETTINGS_HEADER_TABLE_SIZE). It starts at the protocol
    # default, 4,096 bytes, which a peer may use until it acknowledges our
    # first SETTINGS frame.
    getter max_table_size : Int32

    @table : DynamicTable
    @meter : Core::WorkMeter
    @failed = false
    # Set when the advertised maximum dropped below the table's capacity:
    # the next block must start with a size update (RFC 7541, section 4.2).
    @size_update_required = false
    # The literal fields without indexing this decoder made lately, checked
    # well-formed (`Header#known_well_formed?`), in a ring the next new one
    # overwrites. A client that never indexes a field (h2load and many
    # libraries send `:path` and `content-length` so) repeats it with every
    # request; a repeat shares the field made before instead of making new
    # Strings and scanning them again. Never-indexed fields are not kept.
    @list_of_recent_literals = [] of Header
    @next_recent_literal_slot = 0
    # Where a Huffman-coded string is decoded before it becomes a String of
    # its exact size; grown as needed, up to `HUFFMAN_SCRATCH_MAX_BYTES`.
    @huffman_scratch = Bytes.empty

    # *max_table_size* is the table size both sides start with: the
    # protocol default, or a size agreed before the first block.
    def initialize(*, @limits : DecodeLimits, max_table_size : Int32 = DEFAULT_TABLE_SIZE)
      unless 0 <= max_table_size <= Math.max(@limits.max_table_bytes, DEFAULT_TABLE_SIZE)
        raise ArgumentError.new("max_table_size must be between 0 and #{Math.max(@limits.max_table_bytes, DEFAULT_TABLE_SIZE)}")
      end
      @max_table_size = max_table_size
      @table = DynamicTable.new(@max_table_size)
      @meter = Core::WorkMeter.new(@limits.work_budget)
    end

    # Changes the advertised maximum table size, once the peer has
    # acknowledged the SETTINGS frame that carried it. Raises
    # `ArgumentError` for a size over `DecodeLimits#max_table_bytes`.
    def max_table_size=(size : Int32) : Int32
      unless 0 <= size <= @limits.max_table_bytes
        raise ArgumentError.new("max_table_size must be between 0 and #{@limits.max_table_bytes}")
      end
      @size_update_required = true if size < @table.capacity
      @max_table_size = size
    end

    # Returns the dynamic table's current maximum size, as the peer last
    # set it.
    def table_capacity : Int32
      @table.capacity
    end

    # Returns the bytes the dynamic table's entries take.
    def table_size : Int32
      @table.size
    end

    # Returns the number of entries in the dynamic table.
    def table_length : Int32
      @table.length
    end

    # Decodes *block* and returns its fields in order.
    def decode(block : Bytes) : Array(Header)
      list_of_headers = [] of Header
      decode(block) { |header| list_of_headers << header }
      list_of_headers
    end

    # Decodes *block* and yields its fields in order.
    def decode(block : Bytes, & : Header ->) : Nil
      if @failed
        raise DecodingError.new("The decoder failed on an earlier block", Core::Position.new(0_i64))
      end
      if block.size > @limits.max_header_block_bytes
        @failed = true
        raise DecodeLimitError.new("Header block of #{block.size} bytes is over max_header_block_bytes " \
                                   "(#{@limits.max_header_block_bytes})", Core::Position.new(0_i64),
          "max_header_block_bytes", false)
      end
      @meter.restart(@limits.work_budget)
      @meter.add_units(block.size)
      begin
        decode_fields(block) { |header| yield header }
      rescue error : DecodingError | WorkBudgetExceededError
        @failed = true
        raise error
      end
    end

    private def decode_fields(block : Bytes, & : Header ->) : Nil
      position = 0
      list_bytes = 0_i64
      over_list_at = -1
      at_block_start = true
      if @size_update_required && block.empty?
        raise TableSizeError.new("Expected a dynamic table size update", Core::Position.new(0_i64))
      end
      while position < block.size
        start = position
        first = block.to_unsafe[position]
        if first >= 0x80
          index, position = PrefixInteger.decode(block, position, 7)
          header = lookup(index, start)
          charge(position - start, start)
        elsif first >= 0x40
          header, position = read_literal(block, position, 6, start)
          # Scanned once here, so a later block that names the entry by
          # index is not scanned again (`Header#known_well_formed?`).
          header = header.with_syntax_checked
          @table.add(header)
        elsif first >= 0x20
          unless at_block_start
            raise TableSizeError.new("Dynamic table size update after a field", Core::Position.new(start.to_i64))
          end
          size, position = PrefixInteger.decode(block, position, 5)
          if size > @max_table_size
            raise TableSizeError.new("Dynamic table size update to #{size} is over the advertised maximum " \
                                     "#{@max_table_size}", Core::Position.new(start.to_i64))
          end
          @table.capacity = size.to_i32
          @size_update_required = false if size <= @max_table_size
          charge(position - start, start)
          next
        elsif first >= 0x10
          header, position = read_literal(block, position, 4, start)
          header = header.copy_with(never_indexed: true)
        else
          header, position = read_literal_without_indexing(block, position, start)
        end
        if @size_update_required
          raise TableSizeError.new("Expected a dynamic table size update at the start of the block",
            Core::Position.new(start.to_i64))
        end
        at_block_start = false
        list_bytes += header.size
        if list_bytes > @limits.max_header_list_bytes
          over_list_at = start if over_list_at < 0
        else
          # Decoded bytes are charged as they are produced; references past
          # the list limit produce nothing.
          charge(header.size, start) if first >= 0x80
          yield header
        end
      end
      if @size_update_required
        raise TableSizeError.new("Expected a dynamic table size update", Core::Position.new(0_i64))
      end
      if over_list_at >= 0
        raise DecodeLimitError.new("Header list of #{list_bytes} bytes is over max_header_list_bytes " \
                                   "(#{@limits.max_header_list_bytes})", Core::Position.new(over_list_at.to_i64),
          "max_header_list_bytes", true)
      end
    end

    private def charge(count : Int32, offset : Int32) : Nil
      @meter.enforce { Core::Position.new(offset.to_i64) } if @meter.charge(count)
    end

    private def lookup(index : Int64, offset : Int32) : Header
      if index == 0
        raise InvalidIndexError.new("Index 0 is not a table entry", Core::Position.new(offset.to_i64))
      end
      return StaticTable[index.to_i32] if index <= StaticTable::SIZE
      entry = @table[(index - StaticTable::SIZE - 1).to_i32]? if index - StaticTable::SIZE <= Int32::MAX
      return entry if entry
      raise InvalidIndexError.new("Index #{index} is past the end of the tables (#{StaticTable::SIZE + @table.length} " \
                                  "entries)", Core::Position.new(offset.to_i64))
    end

    # Reads a literal field whose name index has a *prefix*-bit prefix.
    private def read_literal(block : Bytes, position : Int32, prefix : Int32, start : Int32) : {Header, Int32}
      index, position = PrefixInteger.decode(block, position, prefix)
      if index == 0
        name, position = read_string(block, position)
      else
        name = lookup(index, start).name
      end
      value, position = read_string(block, position)
      charge(position - start + name.bytesize + value.bytesize, start)
      {Header.new(name, value), position}
    end

    # Reads a literal field without indexing (RFC 7541, section 6.2.2):
    # the same field as one made lately when its name and value repeat
    # (see `@list_of_recent_literals`), otherwise a new field, checked and
    # kept for the next repeat when it is short and well-formed. Charges
    # the work `#read_literal` charges.
    private def read_literal_without_indexing(block : Bytes, position : Int32, start : Int32) : {Header, Int32}
      index, position = PrefixInteger.decode(block, position, 4)
      if index == 0
        name, position = read_string(block, position)
      else
        name = lookup(index, start).name
      end
      value_bytes, position = read_string_bytes(block, position)
      charge(position - start + name.bytesize + value_bytes.size, start)
      if recent = recent_literal(name, value_bytes)
        return {recent, position}
      end
      header = Header.new(name, String.new(value_bytes))
      return {header, position} if header.size > RECENT_LITERAL_MAX_BYTES
      header = header.with_syntax_checked
      keep_recent_literal(header) if header.known_well_formed?
      {header, position}
    end

    # Returns the kept literal field with *name* and a value of
    # *value_bytes*, or nil.
    private def recent_literal(name : String, value_bytes : Bytes) : Header?
      @list_of_recent_literals.each do |header|
        next unless header.value.bytesize == value_bytes.size
        next unless header.name.same?(name) || header.name == name
        return header if header.value.to_slice == value_bytes
      end
      nil
    end

    private def keep_recent_literal(header : Header) : Nil
      if @list_of_recent_literals.size < RECENT_LITERAL_COUNT
        @list_of_recent_literals << header
      else
        @list_of_recent_literals[@next_recent_literal_slot] = header
        @next_recent_literal_slot = (@next_recent_literal_slot + 1) % RECENT_LITERAL_COUNT
      end
    end

    # Reads a string literal (RFC 7541, section 5.2).
    private def read_string(block : Bytes, position : Int32) : {String, Int32}
      bytes, position = read_string_bytes(block, position)
      {String.new(bytes), position}
    end

    # Reads a string literal (RFC 7541, section 5.2) and returns its
    # decoded bytes, which stay valid until the next read: a raw string
    # lies in *block*, a Huffman-coded one in the decoder's scratch buffer.
    private def read_string_bytes(block : Bytes, position : Int32) : {Bytes, Int32}
      if position >= block.size
        raise TruncatedBlockError.new("Header block ends before a string", Core::Position.new(position.to_i64))
      end
      huffman = block.to_unsafe[position] >= 0x80
      start = position
      length, position = PrefixInteger.decode(block, position, 7)
      if length > block.size - position
        raise TruncatedBlockError.new("String of #{length} bytes runs past the end of the header block",
          Core::Position.new(start.to_i64))
      end
      raw = block[position, length.to_i32]
      position += length.to_i32
      return {raw, position} unless huffman
      charge(raw.size * 2, start)
      # The shortest Huffman code is 5 bits.
      capacity = raw.size * 8 // 5
      scratch = @huffman_scratch
      if scratch.size < capacity
        scratch = Bytes.new(Math.max(capacity, 64))
        # A string longer than the kept scratch allows decodes into a
        # buffer of its own, which the collector takes back.
        @huffman_scratch = scratch if capacity <= HUFFMAN_SCRATCH_MAX_BYTES
      end
      written = Huffman.decode(raw, scratch.to_unsafe)
      if written < 0
        raise HuffmanError.new("Huffman string contains EOS or invalid padding", Core::Position.new(start.to_i64))
      end
      {scratch[0, written], position}
    end
  end
end
