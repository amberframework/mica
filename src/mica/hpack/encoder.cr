module Mica::HPACK
  # Encodes the header lists one side sends on one connection, in order,
  # keeping the dynamic table they share. The same lists in the same order
  # always give the same bytes.
  #
  # Each field is sent as:
  # - an indexed field when a table holds the same name and value;
  # - a never-indexed literal when its name is in *never_indexed_names*
  #   (`NEVER_INDEXED_NAMES` unless given)
  #   (so secrets never enter a table where a compression oracle could
  #   probe them, RFC 7541 section 7.1) or the `Header` is marked
  #   `never_indexed`;
  # - otherwise a literal with incremental indexing, naming a table entry
  #   when one has the name.
  #
  # Strings are Huffman-coded when *huffman* is true and the code is no
  # longer than the string (as RFC 7541 Appendix C does).
  #
  # ```
  # encoder = Mica::HPACK::Encoder.new(huffman: false)
  # encoder.encode([Mica::HPACK::Header.new(":method", "GET")]) # => Bytes[0x82]
  # ```
  #
  # WARNING: An encoder is not concurrency-safe; one fiber owns it.
  class Encoder
    # Names whose fields are sent as never-indexed literals unless the
    # encoder is given others: credentials and cookies.
    NEVER_INDEXED_NAMES = {"authorization", "cookie", "proxy-authorization", "set-cookie"}

    # How many fields the encoder sent lately as an index it remembers
    # (`#recent_field_index`), and the largest `Header#size` of a dynamic
    # entry it remembers (a static one costs nothing to keep).
    RECENT_FIELD_COUNT     =   8
    RECENT_FIELD_MAX_BYTES = 256

    # A field sent as an index: its static index, or 0 and the insertion
    # number of its dynamic entry.
    private record RecentField, name : String, value : String, static_index : Int32, insertion : Int64

    # Whether strings are Huffman-coded when that is shorter.
    getter? huffman : Bool

    @table : DynamicTable
    # Names whose fields this encoder sends as never-indexed literals; nil
    # while they are `NEVER_INDEXED_NAMES`, so an encoder with the default
    # names makes no set of its own until `#never_indexed_names` asks.
    @never_indexed_names : Set(String)? = nil
    # Insertion numbers of the dynamic entries, by field and by name; made
    # at the first insertion, so an encoder that sends only static-table
    # fields (a WebSocket's 200 response) makes neither.
    @field_insertions : Hash({String, String}, Int64)? = nil
    @name_insertions : Hash(String, Int64)? = nil
    # Size updates to send at the start of the next block.
    @pending_size_updates = [] of Int32
    # The fields sent lately as an index, in a ring the next one
    # overwrites. A server repeats the same few response fields (`:status`
    # 200, a content type) with every response; finding one here compares
    # a few bytes instead of hashing its name and value into two tables.
    @list_of_recent_fields = [] of RecentField
    @next_recent_field_slot = 0

    # *max_table_size* is the peer's SETTINGS_HEADER_TABLE_SIZE (4,096
    # until its first SETTINGS frame says otherwise). Names in
    # *never_indexed_names* are lowercase, as HTTP/2 sends them.
    def initialize(*, max_table_size : Int32 = DEFAULT_TABLE_SIZE, @huffman : Bool = true,
                   never_indexed_names : Enumerable(String) = NEVER_INDEXED_NAMES)
      @never_indexed_names = never_indexed_names.to_set unless never_indexed_names == NEVER_INDEXED_NAMES
      raise ArgumentError.new("max_table_size must not be negative") if max_table_size < 0
      @table = DynamicTable.new(max_table_size)
    end

    # Returns the names whose fields this encoder sends as never-indexed
    # literals.
    def never_indexed_names : Set(String)
      @never_indexed_names ||= NEVER_INDEXED_NAMES.to_set
    end

    # Returns the dynamic table's maximum size.
    def max_table_size : Int32
      @table.capacity
    end

    # Changes the dynamic table's maximum size, when the peer's
    # SETTINGS_HEADER_TABLE_SIZE changes. The next block starts with the
    # size update(s) that tell the peer (the smallest size first when it
    # went down and up again, RFC 7541 section 4.2).
    def max_table_size=(size : Int32) : Int32
      raise ArgumentError.new("max_table_size must not be negative") if size < 0
      if pending = @pending_size_updates.first?
        @pending_size_updates = size < pending ? [size] : [pending, size]
      else
        @pending_size_updates << size
      end
      @table.resize(size) do |evicted, insertion|
        forget(evicted, insertion)
      end
      size
    end

    # Returns the bytes the dynamic table's entries take.
    def table_size : Int32
      @table.size
    end

    # Encodes *headers* as one header block.
    def encode(headers : Enumerable(Header)) : Bytes
      output = IO::Memory.new
      encode(headers, output)
      output.to_slice
    end

    # Encodes *headers* as one header block written to *output*.
    def encode(headers : Enumerable(Header), output : IO) : Nil
      @pending_size_updates.each { |size| PrefixInteger.encode(output, 0x20_u8, 5, size.to_i64) }
      @pending_size_updates.clear
      headers.each { |header| encode_field(header, output) }
    end

    private def encode_field(header : Header, output : IO) : Nil
      never_indexed = header.never_indexed? || never_indexed_name?(header.name)
      unless never_indexed
        if index = recent_field_index(header) || field_index(header)
          PrefixInteger.encode(output, 0x80_u8, 7, index.to_i64)
          return
        end
      end
      name_index = name_index(header.name)
      if never_indexed
        write_literal(output, 0x10_u8, 4, name_index, header)
      elsif header.size <= @table.capacity
        write_literal(output, 0x40_u8, 6, name_index, header)
        @table.add(header) { |evicted, insertion| forget(evicted, insertion) }
        field_insertions = @field_insertions ||= {} of {String, String} => Int64
        name_insertions = @name_insertions ||= {} of String => Int64
        field_insertions[{header.name, header.value}] = @table.insertions
        name_insertions[header.name] = @table.insertions
        remember_field(header, 0, @table.insertions)
      else
        write_literal(output, 0x00_u8, 4, name_index, header)
      end
    end

    private def field_index(header : Header) : Int32?
      if index = StaticTable::FIELD_INDEX[{header.name, header.value}]?
        remember_field(header, index, 0_i64)
        return index
      end
      field_insertions = @field_insertions
      return nil unless field_insertions
      if insertion = field_insertions[{header.name, header.value}]?
        remember_field(header, 0, insertion)
        dynamic_index(insertion)
      end
    end

    private def never_indexed_name?(name : String) : Bool
      if never_indexed_names = @never_indexed_names
        never_indexed_names.includes?(name)
      else
        NEVER_INDEXED_NAMES.includes?(name)
      end
    end

    # Returns the index of *header* when it is among the fields sent lately
    # and, for a dynamic entry, still in the table; otherwise nil, and the
    # tables decide (`#field_index`).
    private def recent_field_index(header : Header) : Int32?
      name = header.name
      value = header.value
      @list_of_recent_fields.each do |field|
        next unless field.value.bytesize == value.bytesize
        next unless field.name.same?(name) || field.name == name
        next unless field.value.same?(value) || field.value == value
        return field.static_index if field.static_index > 0
        # Entries still in the table are the newest `length` insertions.
        return dynamic_index(field.insertion) if field.insertion > @table.insertions - @table.length
      end
      nil
    end

    private def remember_field(header : Header, static_index : Int32, insertion : Int64) : Nil
      # A long field stays out of the ring, so the ring never keeps a
      # large evicted entry's Strings alive.
      return if static_index == 0 && header.size > RECENT_FIELD_MAX_BYTES
      field = RecentField.new(header.name, header.value, static_index, insertion)
      if @list_of_recent_fields.size < RECENT_FIELD_COUNT
        @list_of_recent_fields << field
      else
        @list_of_recent_fields[@next_recent_field_slot] = field
        @next_recent_field_slot = (@next_recent_field_slot + 1) % RECENT_FIELD_COUNT
      end
    end

    private def name_index(name : String) : Int32
      if index = StaticTable::NAME_INDEX[name]?
        return index
      end
      name_insertions = @name_insertions
      if name_insertions && (insertion = name_insertions[name]?)
        return dynamic_index(insertion)
      end
      0
    end

    private def dynamic_index(insertion : Int64) : Int32
      (StaticTable::SIZE + @table.insertions - insertion + 1).to_i32
    end

    private def forget(evicted : Header, insertion : Int64) : Nil
      key = {evicted.name, evicted.value}
      field_insertions = @field_insertions
      field_insertions.delete(key) if field_insertions && field_insertions[key]? == insertion
      name_insertions = @name_insertions
      name_insertions.delete(evicted.name) if name_insertions && name_insertions[evicted.name]? == insertion
    end

    private def write_literal(output : IO, pattern : UInt8, prefix : Int32, name_index : Int32, header : Header) : Nil
      PrefixInteger.encode(output, pattern, prefix, name_index.to_i64)
      write_string(output, header.name) if name_index == 0
      write_string(output, header.value)
    end

    private def write_string(output : IO, text : String) : Nil
      bytes = text.to_slice
      if @huffman
        coded_size = Huffman.encoded_size(bytes)
        if coded_size <= bytes.size
          PrefixInteger.encode(output, 0x80_u8, 7, coded_size.to_i64)
          Huffman.encode(bytes, output)
          return
        end
      end
      PrefixInteger.encode(output, 0x00_u8, 7, bytes.size.to_i64)
      output.write(bytes)
    end
  end
end
