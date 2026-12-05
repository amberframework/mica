module Mica::HPACK
  # One header field. *never_indexed* marks a field sent or received as a
  # never-indexed literal (RFC 7541, section 6.2.3): an intermediary must
  # forward it the same way, and an encoder never adds it to a table.
  #
  # `#known_well_formed?` records that the field already passed
  # `#syntax_violation`, so `HTTP2::FieldRules` need not scan its bytes
  # again. Only `#with_syntax_checked` sets it: `StaticTable` entries carry
  # it, and a `Decoder` sets it on a well-formed field it adds to its
  # dynamic table, so a field a later block takes from either table by
  # index is scanned at most once per connection. The mark is internal,
  # not a record field: `.new`, `#copy_with` and `#clone` return an
  # unmarked field, and `==` and `hash` ignore it.
  record Header, name : String, value : String, never_indexed : Bool = false do
    @known_well_formed = false

    # Returns true for a never-indexed field.
    def never_indexed? : Bool
      @never_indexed
    end

    # Returns true when the field is known to break no rule of
    # `#syntax_violation`; false when it has not been checked.
    def known_well_formed? : Bool
      @known_well_formed
    end

    # Returns the size RFC 7541 section 4.1 gives the field: its name and
    # value bytes plus `ENTRY_OVERHEAD`.
    def size : Int32
      @name.bytesize + @value.bytesize + ENTRY_OVERHEAD
    end

    # Returns the field syntax rule (RFC 9113 section 8.2.1) the name or
    # value breaks, or nil, scanning every byte. A name is not empty, holds
    # no byte in 0x00 to 0x20, 'A' to 'Z' or 0x7f to 0xff, and holds a colon
    # only as the first byte of a pseudo-header field. A value holds no NUL,
    # CR or LF and neither starts nor ends with a space or tab.
    def syntax_violation : String?
      return "Empty field name" if @name.empty?
      @name.to_slice.each_with_index do |byte, index|
        if byte <= 0x20 || (0x41 <= byte <= 0x5a) || byte >= 0x7f || (byte == 0x3a && index > 0)
          return "Field name #{@name.inspect} holds byte 0x#{byte.to_s(16).rjust(2, '0')}"
        end
      end
      value = @value.to_slice
      value.each do |byte|
        return "Field #{@name} has a NUL, CR or LF in its value" if byte == 0 || byte == 0x0a || byte == 0x0d
      end
      unless value.empty?
        first = value[0]
        last = value[value.size - 1]
        if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09
          return "Field #{@name} value starts or ends with whitespace"
        end
      end
      nil
    end

    # Returns this field marked `known_well_formed?` when it breaks no rule
    # of `#syntax_violation`, otherwise the field unchanged.
    def with_syntax_checked : Header
      return self if @known_well_formed || syntax_violation
      checked = Header.new(@name, @value, @never_indexed)
      checked.mark_known_well_formed
      checked
    end

    protected def mark_known_well_formed : Nil
      @known_well_formed = true
    end

    # Returns true when *other* has the same name, value and
    # `never_indexed?`; `known_well_formed?` is not compared.
    def ==(other : Header) : Bool
      @name == other.name && @value == other.value && @never_indexed == other.never_indexed?
    end

    # Hashes the name, value and `never_indexed?`, as `==` compares them.
    def hash(hasher)
      hasher = @name.hash(hasher)
      hasher = @value.hash(hasher)
      @never_indexed.hash(hasher)
    end
  end
end
