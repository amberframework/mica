require "spec"

# Runs scripts/check_static_array_constants.cr over the fixtures and over
# Mica's own src with the compiler that runs the suite (`CRYSTAL`, or
# `crystal`).
private ROOT     = File.expand_path("../..", __DIR__)
private FIXTURES = File.join(__DIR__, "check_static_array_constants_fixtures")

private record ScriptRun, exit_code : Int32, output : String

private def crystal_command : String
  ENV["CRYSTAL"]? || "crystal"
end

private def run_script(path : String) : ScriptRun
  output = IO::Memory.new
  status = Process.run(crystal_command,
    ["run", File.join(ROOT, "scripts", "check_static_array_constants.cr"), "--", path],
    output: output, error: output)
  ScriptRun.new(status.exit_code, output.to_s)
end

describe "scripts/check_static_array_constants.cr" do
  it "names every table over 1,024 bytes filled one element at a time, with its line, and exits 1" do
    script_run = run_script(File.join(FIXTURES, "offending"))
    script_run.exit_code.should eq(1), script_run.output

    list_of_reported_lines = script_run.output.lines.compact_map do |line|
      match = line.match(/tables\.cr:(\d+):\d+: /)
      match ? match[1].to_i : nil
    end
    # TABLE (a begin block), WORDS (a literal), build_rows (a return
    # type), ROWS (a call to it), SIZED (a length from a constant),
    # @@scratch (a class variable), PAIR (a struct holding 1,600 bytes)
    # LOOKUP (a Bytes literal), @@typed (a typed class variable), CHOSEN (a
    # ternary), BRANCHED (an if), PICKED (a case), HELD (a record), NESTED
    # (a struct in a struct), lazy_table and shared_table (class_getter and
    # class_property), NOT_MARKED (a marker only in a trailing comment above),
    # Big::BOX (a struct named in a nested module), QUOTED (the marker inside
    # a string on its line), AFTER_STRING (the marker on a line of a
    # multi-line string above), PAIRS (a tuple), NAMED (a named tuple) and
    # GENERIC (a generic struct's own field), TUPLE_PAST and NAMED_PAST
    # (1,028 bytes, one group past the limit).
    list_of_reported_lines.sort.should eq([5, 11, 34, 38, 40, 42, 53, 58, 117, 120, 122, 130, 137, 149, 152, 153, 157,
                                           165, 169, 174, 177, 178, 185, 188, 189])

    script_run.output.should contain("Offending::TABLE builds 8192 bytes of StaticArray by value")
    script_run.output.should contain("Offending::WORDS builds 1040 bytes of StaticArray by value")
    script_run.output.should contain("Offending::build_rows returns 2048 bytes of StaticArray by value")
    script_run.output.should contain("Offending::PAIR builds 1600 bytes of StaticArray by value")
    script_run.output.should contain("Offending::LOOKUP stores a Slice literal of 1100 bytes one element at a time")
    script_run.output.should contain("Offending::@@typed builds 8192 bytes of StaticArray by value")
    script_run.output.should contain("Offending::PICKED builds 2048 bytes of StaticArray by value")
    script_run.output.should contain("Offending::HELD builds 2048 bytes of StaticArray by value")
    script_run.output.should contain("Offending::NESTED builds 1600 bytes of StaticArray by value")
    script_run.output.should contain("Offending::@@lazy_table builds 8192 bytes of StaticArray by value")
    script_run.output.should contain("Offending::Big::BOX builds 4096 bytes of StaticArray by value")
    script_run.output.should contain("Offending::QUOTED builds 8192 bytes of StaticArray by value")
    script_run.output.should contain("Offending::AFTER_STRING builds 8192 bytes of StaticArray by value")
    script_run.output.should contain("Offending::PAIRS builds 2400 bytes of StaticArray by value")
    script_run.output.should contain("Offending::NAMED builds 2400 bytes of StaticArray by value")
    script_run.output.should contain("Offending::GENERIC builds 2048 bytes of StaticArray by value")
    script_run.output.should contain("Offending::TUPLE_PAST builds 1028 bytes of StaticArray by value")
    script_run.output.should contain("Offending::NAMED_PAST builds 1028 bytes of StaticArray by value")
    script_run.output.should contain("25 tables over 1024 bytes filled one element at a time in 1 file")
  end

  it "passes over slices, small arrays and tuples of them (1,024 bytes exactly, too), uninitialized storage, locals, pointers, marked lines (a marker after a string holding #, too) and same-named small structs" do
    script_run = run_script(File.join(FIXTURES, "clean"))
    script_run.exit_code.should eq(0), script_run.output
    script_run.output.should contain("0 tables over 1024 bytes filled one element at a time in 1 file")
  end

  it "finds none in Mica's own src" do
    script_run = run_script(File.join(ROOT, "src"))
    script_run.exit_code.should eq(0), script_run.output
  end
end
