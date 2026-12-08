require "../src/mica/deflate"
data = Bytes.new(200_003) { |i| (i * 7 + (i >> 8)).to_u8! }
puts "crc #{Mica::Deflate::CRC32.update(0_u32, data).to_s(16)} tables #{Mica::Deflate::CRC32.update_with_tables(0_u32, data.to_unsafe, data.size).to_s(16)} #{Mica::Core::ProcessorKernels.chosen_variants}"
