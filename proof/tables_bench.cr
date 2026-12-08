# Time to build the four tables, as each version of shift_tables does it.
TABLE = Slice(UInt32).new(256) { |i| c = i.to_u32; 8.times { c = (c & 1) == 1 ? (c >> 1) ^ 0xEDB88320_u32 : c >> 1 }; c }
POWERS = {4096 => 0x09FE548F_u32, 8192 => 0x83852D0F_u32, 256 => 0xEC447F11_u32, 512 => 0x8E7EA170_u32}
@[AlwaysInline]
def crc32x(crc : UInt32, data : UInt64) : UInt32
  result = 0_u32
  asm(".arch_extension crc\n\tcrc32x ${0:w}, ${1:w}, $2" : "=r"(result) : "r"(crc), "r"(data))
  result
end
@[NoInline]
def before(bytes : Int32)
  tables = Slice(UInt32).new(1024, 0_u32)
  32.times do |bit|
    value = 1_u32 << bit
    (bytes // 8).times { value = crc32x(value, 0_u64) }
    256.times { |index| tables[(bit >> 3) * 256 + index] ^= value if index & (1 << (bit & 7)) != 0 }
  end
  tables
end
@[NoInline]
def after(bytes : Int32)
  value = POWERS[bytes]
  tables = Slice(UInt32).new(1024, 0_u32)
  31.downto(0) do |bit|
    256.times { |index| tables[(bit >> 3) * 256 + index] ^= value if index & (1 << (bit & 7)) != 0 }
    value = (value & 1) == 1 ? (value >> 1) ^ 0xEDB88320_u32 : value >> 1
  end
  tables
end
sizes = [4096, 8192, 256, 512]
puts "tables equal: #{sizes.all? { |s| before(s) == after(s) }}"
{% for name in %w[before after before after] %}
  times = Array.new(201) { t = Time.instant; sizes.each { |s| {{name.id}}(s) }; (Time.instant - t).total_microseconds }.sort
  puts "build all four tables, {{name.id}}: median #{times[100].round(1)} us"
{% end %}
