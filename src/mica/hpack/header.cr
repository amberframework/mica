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
  # index is scanned at most once per connection. The same scan sets
  # `#fits_http1_field_syntax?`, so a server that copies the field into an
  # `HTTP::Headers` need not check its bytes a third time. The marks are
  # internal, not record fields: `.new`, `#copy_with` and `#clone` return
  # an unmarked field, and `==` and `hash` ignore them.
  record Header, name : String, value : String, never_indexed : Bool = false do
    @known_well_formed = false
    @fits_http1_field_syntax = false

    # Returns true for a never-indexed field.
    def never_indexed? : Bool
      @never_indexed
    end

    # Returns true when the field is known to break no rule of
    # `#syntax_violation`; false when it has not been checked.
    def known_well_formed? : Bool
      @known_well_formed
    end

    # Returns true when the field is `#known_well_formed?` and also keeps
    # the stricter byte rules of RFC 9110 that `HTTP::Headers` checks on
    # every `add`: each name byte after an optional leading colon is a
    # token character (section 5.6.2), and each value byte is HTAB, SP, a
    # visible ASCII character or 0x80 to 0xff (section 5.5). False when the
    # field has not been checked, or holds a byte only HTTP/2 allows.
    def fits_http1_field_syntax? : Bool
      @fits_http1_field_syntax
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
      checked_syntax.first
    end

    # Returns this field marked `known_well_formed?` when it breaks no rule
    # of `#syntax_violation`, otherwise the field unchanged. The marked
    # field also records `#fits_http1_field_syntax?` from the same scan.
    def with_syntax_checked : Header
      return self if @known_well_formed
      violation, fits_http1_field_syntax = checked_syntax
      return self if violation
      checked = Header.new(@name, @value, @never_indexed)
      checked.mark_known_well_formed(fits_http1_field_syntax)
      checked
    end

    protected def mark_known_well_formed(fits_http1_field_syntax : Bool) : Nil
      @known_well_formed = true
      @fits_http1_field_syntax = fits_http1_field_syntax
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

  # The private members of `Header` live in this reopening, outside the
  # `record` block: `crystal docs` cannot parse a documented private
  # constant or method inside a macro block.

  struct Header
    # The bytes RFC 9110 allows in a token (`tchar`, section 5.6.2), which
    # is what a field name is: element *byte* is true for each of them.
    private TOKEN_BYTES = begin
      map = StaticArray(Bool, 256).new(false)
      "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!#$%&'*+-.^_`|~".each_byte do |byte|
        map[byte] = true
      end
      map
    end

    # Scans every byte once. Returns the rule of `#syntax_violation` the
    # field breaks, or nil, and whether it also keeps the rules of
    # `#fits_http1_field_syntax?`.
    private def checked_syntax : {String?, Bool}
      return {"Empty field name", false} if @name.empty?
      fits_http1_field_syntax = true
      @name.to_slice.each_with_index do |byte, index|
        if byte <= 0x20 || (0x41 <= byte <= 0x5a) || byte >= 0x7f || (byte == 0x3a && index > 0)
          return {"Field name #{@name.inspect} holds byte 0x#{byte.to_s(16).rjust(2, '0')}", false}
        end
        is_leading_colon = index == 0 && byte == 0x3a
        fits_http1_field_syntax = false unless TOKEN_BYTES[byte] || is_leading_colon
      end
      value = @value.to_slice
      value.each do |byte|
        if byte == 0 || byte == 0x0a || byte == 0x0d
          return {"Field #{@name} has a NUL, CR or LF in its value", false}
        end
        fits_http1_field_syntax = false if (byte < 0x20 && byte != 0x09) || byte == 0x7f
      end
      unless value.empty?
        first = value[0]
        last = value[value.size - 1]
        if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09
          return {"Field #{@name} value starts or ends with whitespace", false}
        end
      end
      {nil, fits_http1_field_syntax}
    end
  end
end
