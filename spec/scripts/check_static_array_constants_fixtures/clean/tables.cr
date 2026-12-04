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
