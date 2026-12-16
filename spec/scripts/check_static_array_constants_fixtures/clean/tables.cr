# Nothing here builds a StaticArray over 1,024 bytes by value.
module Clean
  TABLE = begin
    table = Slice(UInt32).new(2048, 0_u32)
    table[1] = 7_u32
    table
  end

  WORDS = Slice(UInt32).literal(1, 2, 3)

  SMALL = StaticArray(UInt8, 256).new(0_u8)

  SHORT = Bytes[1, 2, 3]

  @@storage = uninitialized StaticArray(UInt64, 1024)

  # mica: static array by value
  KEPT = StaticArray(UInt32, 512).new(0_u32)

  def self.fill(rows : StaticArray(UInt64, 256)*) : Nil
    rows.value[0] = 1_u64
  end

  def self.local_rows : UInt64
    rows = StaticArray(UInt64, 256).new(0_u64)
    rows[0]
  end
end

# A small struct named like a large one elsewhere is not mistaken for it.
module Small
  struct Pair
    @data = StaticArray(UInt8, 8).new(0_u8)
  end

  PAIR = Pair.new
end

module Large
  struct Pair
    @data = uninitialized StaticArray(UInt32, 2048)
  end
end

# Static storage filled in place and read through a read-only Slice.
module InPlace
  @@storage = uninitialized StaticArray(UInt32, 2048)

  TABLE = begin
    table = Slice.new(pointerof(@@storage).as(UInt32*), 2048)
    table[0] = 1_u32
    Slice.new(table.to_unsafe, table.size, read_only: true)
  end

  # A real comment marker after a string that holds a `#` still counts.
  TAGGED = {StaticArray(UInt32, 2048).new(0_u32), "#"} # mica: static array by value

  # A tuple of small StaticArrays stays under the limit.
  SMALL_PAIR = {StaticArray(UInt32, 100).new(0_u32), StaticArray(UInt32, 100).new(0_u32)}

  # Exactly at the limit: 1,024 bytes in a tuple and a named tuple.
  TUPLE_AT_LIMIT = {StaticArray(UInt32, 128).new(0_u32), StaticArray(UInt32, 128).new(0_u32)}
  NAMED_AT_LIMIT = {low: StaticArray(UInt32, 128).new(0_u32), high: StaticArray(UInt32, 128).new(0_u32)}
end
