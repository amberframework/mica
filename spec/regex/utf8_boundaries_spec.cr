require "../spec_helper"

# Boundary specs for RFC 3629 section 4 (well-formed UTF-8 only) through
# Mica::Regex: each sequence below follows the byte `a`, so it starts at
# byte offset 1, first as part of a pattern and then as part of a
# haystack.

private TRUSTED = Mica::Regex::CompileLimits::TRUSTED_PATTERN
private LIMITS  = Mica::Regex::SearchLimits::REQUEST

# The smallest and largest scalar value of each sequence length, and the
# edges around the surrogates.
private WELL_FORMED = {
  "U+0080"   => Bytes[0xC2, 0x80],
  "U+0800"   => Bytes[0xE0, 0xA0, 0x80],
  "U+10000"  => Bytes[0xF0, 0x90, 0x80, 0x80],
  "U+D7FF"   => Bytes[0xED, 0x9F, 0xBF],
  "U+E000"   => Bytes[0xEE, 0x80, 0x80],
  "U+10FFFF" => Bytes[0xF4, 0x8F, 0xBF, 0xBF],
}

# One step below each smallest form (overlong).
private OVERLONG = {
  "C1 BF"       => Bytes[0xC1, 0xBF],
  "E0 9F BF"    => Bytes[0xE0, 0x9F, 0xBF],
  "F0 8F BF BF" => Bytes[0xF0, 0x8F, 0xBF, 0xBF],
}

# One step above a largest form: an encoded surrogate, a value above
# U+10FFFF, and a sequence cut short at the end.
private PAST_THE_TOP = {
  "ED A0 80 (U+D800)"      => Bytes[0xED, 0xA0, 0x80],
  "F4 90 80 80 (U+110000)" => Bytes[0xF4, 0x90, 0x80, 0x80],
  "E2 82 at the end"       => Bytes[0xE2, 0x82],
}

private def after_a(sequence : Bytes) : Bytes
  bytes = Bytes.new(sequence.size + 1, 0x61_u8)
  sequence.copy_to(bytes + 1)
  bytes
end

describe "Mica::Regex UTF-8 well-formedness (RFC 3629 4)" do
  context "at the boundary: the smallest and largest sequence of each length" do
    WELL_FORMED.each do |name, sequence|
      it "accepts #{name} in a pattern and matches it literally" do
        Mica::Regex::Syntax.error?(after_a(sequence), dialect: :crystal, compile_limits: TRUSTED).should be_nil
        text = String.new(after_a(sequence))
        compiled = Mica::Regex::Expression.new(text, compile_limits: TRUSTED)
        compiled.match(text, limits: LIMITS).try(&.[0]).should eq(text)
      end

      it "accepts #{name} in a haystack, where `.` matches it as one character" do
        haystack = String.new(after_a(sequence))
        match = Mica::Regex::Expression.new("a(.)", compile_limits: TRUSTED).match!(haystack, limits: LIMITS)
        match[1].should eq(String.new(sequence))
        match.byte_begin(1).should eq(1)
        match.byte_end(1).should eq(1 + sequence.size)
      end
    end
  end

  {"one step below the smallest" => OVERLONG, "one step above the largest" => PAST_THE_TOP}.each do |edge, list_of_sequences|
    context "just past the boundary: #{edge}" do
      list_of_sequences.each do |name, sequence|
        it "refuses #{name} in a pattern with a SyntaxError at byte 1" do
          error = Mica::Regex::Syntax.error?(after_a(sequence), dialect: :crystal, compile_limits: TRUSTED)
          error.should be_a(Mica::Regex::SyntaxError)
          syntax_error = error.as(Mica::Regex::SyntaxError)
          syntax_error.byte_offset.should eq(1)
          syntax_error.detail.should start_with("invalid UTF-8 in the pattern")
          raised = expect_raises(Mica::Regex::SyntaxError) do
            Mica::Regex::Expression.new(String.new(after_a(sequence)), compile_limits: TRUSTED)
          end
          raised.byte_offset.should eq(1)
          raised.detail.should start_with("invalid UTF-8 in the pattern")
        end

        it "refuses #{name} in a haystack with Mica::EncodingError at byte 1" do
          compiled = Mica::Regex::Expression.new(".", compile_limits: TRUSTED)
          error = expect_raises(Mica::EncodingError) { compiled.match(String.new(after_a(sequence)), limits: LIMITS) }
          error.detail.should eq("The haystack is not valid UTF-8")
          error.byte_offset.should eq(1)
        end
      end
    end
  end
end
