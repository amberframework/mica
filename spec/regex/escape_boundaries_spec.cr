require "../spec_helper"

# Boundary tables for the code point escapes `\x{...}`, `\o{...}` and
# `\N{U+...}` (UTS #18 RL1.1 Hex Notation; PCRE2 pcre2pattern "Non-printing
# characters"): every code point from U+0000 to U+10FFFF can be written,
# one past U+10FFFF is refused, and so are the surrogates U+D800 to U+DFFF,
# which UTF-8 cannot encode (RFC 3629 section 3). The byte offsets are the
# ones PCRE2 10.49 reports for the same patterns (testinput5:84-102,
# testinput11:317 in spec/regex/fixtures/pcre2_syntax_verdicts.json): the
# byte after the digits and any trailing spaces.

private TRUSTED = Mica::Regex::CompileLimits::TRUSTED_PATTERN
private SEARCH  = Mica::Regex::SearchLimits::REQUEST

private TOO_LARGE  = "character code point value in \\x{} or \\o{} is too large"
private SURROGATE  = "disallowed Unicode code point (>= 0xd800 && <= 0xdfff)"
private NO_DIGITS  = "digits missing after \\x or in \\x{} or \\o{} or \\N{U+}"
private CODE_POINT = Mica::Regex::CodePointSet::MAX_CODE_POINT

# True when the whole of *subject* matches the single escape *escape*.
private def whole_match?(escape : String, subject : String) : Bool
  Mica::Regex::Expression.new("\\A#{escape}\\z", compile_limits: TRUSTED).matches?(subject, limits: SEARCH)
end

# Asserts that *pattern* is refused with exactly *detail* at *byte_offset*.
private def refuse(pattern : String, detail : String, byte_offset : Int32) : Nil
  error = expect_raises(Mica::Regex::SyntaxError) do
    Mica::Regex::Syntax.check(pattern, dialect: :crystal, compile_limits: TRUSTED)
  end
  error.should_not be_a(Mica::Regex::UnsupportedConstructError)
  error.detail.should eq(detail)
  error.byte_offset.should eq(byte_offset)
end

describe Mica::Regex::Parser do
  describe "code point escapes up to U+10FFFF" do
    context "at the boundary: U+0000 and U+10FFFF in every form" do
      it_satisfies "REGEX-R1-literals", "reads \\x{0}, \\o{0} and \\N{U+0} as U+0000" do
        {"\\x{0}", "\\o{0}", "\\N{U+0}"}.each do |escape|
          whole_match?(escape, "\u{0}").should be_true
          whole_match?(escape, "").should be_false
          whole_match?(escape, "\u{1}").should be_false
        end
      end

      it_satisfies "REGEX-R1-literals", "reads \\x{10FFFF}, \\o{4177777} and \\N{U+10FFFF} as U+10FFFF, in and out of a class" do
        CODE_POINT.should eq(0x10FFFF)
        {"\\x{10FFFF}", "\\o{4177777}", "\\N{U+10FFFF}", "[\\x{10FFFF}]", "[\\o{4177777}]", "[\\N{U+10FFFF}]",
         "\\x{0000010FFFF}", "\\x{ 10ffff }"}.each do |escape|
          whole_match?(escape, "\u{10FFFF}").should be_true
          whole_match?(escape, "\u{10FFFE}").should be_false
        end
      end
    end

    context "just past the boundary: U+110000, and digits missing below U+0000" do
      it_satisfies "REGEX-R1-errors", "refuses U+110000 in every form at the byte after the digits" do
        refuse("\\x{110000}", TOO_LARGE, 9)
        refuse("\\o{4200000}", TOO_LARGE, 10)
        refuse("\\N{U+110000}", TOO_LARGE, 11)
        refuse("[\\x{110000}]", TOO_LARGE, 10)
        refuse("[\\N{U+110000}]", TOO_LARGE, 12)
        # Leading zeros do not hide the overflow.
        refuse("\\x{000110000}", TOO_LARGE, 12)
        refuse("\\x{ffffffff}", TOO_LARGE, 11)
      end

      it_satisfies "REGEX-R1-errors", "refuses an escape with no digits, the edge below U+0000" do
        refuse("\\x{}", NO_DIGITS, 3)
        refuse("\\o{}", NO_DIGITS, 3)
        refuse("\\N{U+}", NO_DIGITS, 5)
      end
    end
  end

  describe "surrogate code points refused in escapes" do
    context "at the boundary: U+D7FF below the surrogates and U+E000 above them" do
      it_satisfies "REGEX-R1-literals", "reads U+D7FF and U+E000 in every form" do
        {"\\x{d7ff}", "\\o{153777}", "\\N{U+D7FF}", "[\\x{d7ff}]"}.each do |escape|
          whole_match?(escape, "\u{D7FF}").should be_true
          whole_match?(escape, "\u{E000}").should be_false
        end
        {"\\x{e000}", "\\o{160000}", "\\N{U+E000}", "[\\x{e000}]"}.each do |escape|
          whole_match?(escape, "\u{E000}").should be_true
          whole_match?(escape, "\u{D7FF}").should be_false
        end
      end
    end

    context "just past the boundary: U+D800 and U+DFFF" do
      it_satisfies "REGEX-R1-errors", "refuses U+D800, one step into the surrogates from below, in every form" do
        refuse("\\x{d800}", SURROGATE, 7)
        refuse("\\o{154000}", SURROGATE, 9)
        refuse("\\N{U+D800}", SURROGATE, 9)
        refuse("[\\x{d800}]", SURROGATE, 8)
      end

      it_satisfies "REGEX-R1-errors", "refuses U+DFFF, one step into the surrogates from above, in every form" do
        refuse("\\x{dfff}", SURROGATE, 7)
        refuse("\\o{157777}", SURROGATE, 9)
        refuse("\\N{U+DFFF}", SURROGATE, 9)
        refuse("[\\x{dfff}]", SURROGATE, 8)
      end
    end
  end
end
