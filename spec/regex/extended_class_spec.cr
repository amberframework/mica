require "../spec_helper"

# PCRE2's Perl extended class `(?[...])` (UTS #18 RL1.3 Subtraction and
# Intersection; PCRE2 10.49 pcre2pattern "Perl extended character
# classes"): classes combined with `&` (intersection), `+` and `|`
# (union), `-` (difference), `^` (symmetric difference) and the prefix
# `!` (complement). `!` binds tightest, then `&`; the rest share the
# lowest precedence and group left to right. Every expected verdict,
# message and byte offset below is the one pcre2test 10.49 (built from the
# sha256-pinned archive in conformance/regex/pcre2/manifest.json) gives
# under UTF | UCP | DUPNAMES.

private alias CompileLimits = Mica::Regex::CompileLimits

private TRUSTED = CompileLimits::TRUSTED_PATTERN
private SEARCH  = Mica::Regex::SearchLimits::REQUEST

# The code points among *candidates* that the whole of *pattern* matches.
private def members(pattern : String, candidates : Enumerable(Char)) : String
  expression = Mica::Regex::Expression.new("\\A(?:#{pattern})\\z", compile_limits: TRUSTED)
  String.build do |io|
    candidates.each { |char| io << char if expression.matches?(char.to_s, limits: SEARCH) }
  end
end

private LETTERS = 'a'..'f'

# Asserts that *pattern* is refused with exactly *detail* at *byte_offset*.
private def refuse(pattern : String, detail : String, byte_offset : Int32) : Nil
  error = expect_raises(Mica::Regex::SyntaxError) do
    Mica::Regex::Syntax.check(pattern, dialect: :crystal, compile_limits: TRUSTED)
  end
  error.should_not be_a(Mica::Regex::UnsupportedConstructError)
  error.detail.should eq(detail)
  error.byte_offset.should eq(byte_offset)
end

private def check(pattern : String, limits : CompileLimits = TRUSTED) : Mica::Regex::Syntax::Report
  Mica::Regex::Syntax.check(pattern, dialect: :crystal, compile_limits: limits)
end

private def class_limit_error(pattern : String, limits : CompileLimits) : Mica::Regex::CompileLimitError
  expect_raises(Mica::Regex::CompileLimitError) { check(pattern, limits) }
end

# `(?[` followed by *groups* open parentheses around *innermost*.
private def nested(groups : Int32, innermost : String) : String
  "(?[" + "(" * groups + innermost + ")" * groups + "])"
end

describe "(?[...]) extended classes" do
  describe "operators" do
    it_satisfies "REGEX-R1-extended-classes", "intersects and subtracts Unicode properties, as #192 asks" do
      greek_letters = Mica::Regex::Expression.new("\\A(?[\\p{L} & \\p{Greek}])\\z", compile_limits: TRUSTED)
      greek_letters.matches?("\u{3B1}", limits: SEARCH).should be_true
      greek_letters.matches?("a", limits: SEARCH).should be_false
      greek_letters.matches?("\u{375}", limits: SEARCH).should be_false # GREEK LOWER NUMERAL SIGN, Sk
      lower_letters = Mica::Regex::Expression.new("\\A(?[\\p{L} - \\p{Lu}])\\z", compile_limits: TRUSTED)
      lower_letters.matches?("a", limits: SEARCH).should be_true
      lower_letters.matches?("A", limits: SEARCH).should be_false
    end

    it_satisfies "REGEX-R1-extended-classes", "reads &, + and |, -, ^ and ! over nested classes" do
      members("(?[ [a-d] & [c-f] ])", LETTERS).should eq("cd")
      members("(?[ [ab] + [ef] ])", LETTERS).should eq("abef")
      members("(?[ [ab] | [ef] ])", LETTERS).should eq("abef")
      members("(?[ [a-d] - [bc] ])", LETTERS).should eq("ad")
      members("(?[ [a-d] ^ [c-f] ])", LETTERS).should eq("abef")
      members("(?[ ! [a-d] ])", LETTERS).should eq("ef")
      members("(?[ !! [a-d] ])", LETTERS).should eq("abcd")
      members("(?[ \\d & \\p{L} ])", LETTERS).should eq("")
    end

    it_satisfies "REGEX-R1-extended-classes", "binds ! tightest, then &, and groups the rest left to right" do
      members("(?[ [a-c] + [e] & [b] ])", LETTERS).should eq("abc")
      members("(?[ ([a-c] + [e]) & [b] ])", LETTERS).should eq("b")
      members("(?[ [a-c] - [b] + [b] ])", LETTERS).should eq("abc")
      members("(?[ [a-c] - ([b] + [b]) ])", LETTERS).should eq("ac")
      members("(?[ ! [a] & [a-c] ])", LETTERS).should eq("bc")
      members("(?[ ! ([a] & [a-c]) ])", LETTERS).should eq("bcdef")
      members("(?[ [a-d] ^ [b] - [a] ])", LETTERS).should eq("cd")
    end
  end

  describe "operands" do
    it_satisfies "REGEX-R1-extended-classes", "takes escapes, properties, POSIX classes and nested classes as operands" do
      members("(?[ \\x61 + \\x{62} + \\143 + \\o{144} ])", LETTERS).should eq("abcd")
      members("(?[ [:alpha:] & [a0] ])", LETTERS).should eq("a")
      members("(?[ [:^alpha:] & [a0] ])", ['a', '0']).should eq("0")
      members("(?[ \\P{L} & [a1] ])", ['a', '1']).should eq("1")
      members("(?[ [^a] & [a-c] ])", LETTERS).should eq("bc")
      members("(?[ [\\^ a] ])", ['^', 'a', ' ']).should eq("^a")
      members("(?[ [ ] ] ])", [']', ' ']).should eq("]")
      members("(?[ [a-] ])", ['a', '-']).should eq("a-")
      members("(?[ \\b + \\k + \\g ])", ['\b', 'k', 'g']).should eq("\bkg")
      members("(?[\t(\t[\t^\tz\t]\t) ])", ['z', 'a']).should eq("a")
    end

    it_satisfies "REGEX-R1-extended-classes", "folds each operand by its own options before combining, as PCRE2 does" do
      members("(?i)(?[ [a-z] - [k] ])", ['k', 'K', '\u{212A}', 'j', 'J']).should eq("jJ")
      members("(?i)(?[ \\x41 ])", ['a', 'A']).should eq("aA")
      members("(?i)(?[ ! [a] ])", ['a', 'A', 'b']).should eq("b")
      members("(?ir)(?[ [a-z] & [k] ])", ['k', 'K', '\u{212A}']).should eq("kK")
      members("(?i)(?[ \\p{Lu} ])", ['a', 'A']).should eq("aA")
    end

    it_satisfies "REGEX-R1-extended-classes", "makes one class that quantifiers repeat and that ignores (?x) outside" do
      Mica::Regex::Expression.new("\\A(?[ [a] + [b] ])+\\z", compile_limits: TRUSTED).matches?("abba", limits: SEARCH).should be_true
      Mica::Regex::Syntax.translate("(?[ [a] + [b] ])", dialect: :crystal, compile_limits: TRUSTED).root.to_s.should eq("[ab]")
      check("(?[[a]])(x)(?[[b]])").capture_count.should eq(1)
    end
  end

  describe "malformed expressions" do
    it_satisfies "REGEX-R1-errors", "refuses misplaced operators at PCRE2's offsets" do
      refuse("(?[&\\d])", "unexpected operator in extended character class (no preceding operand)", 4)
      refuse("(?[ \\d -- \\w ])", "unexpected operator in extended character class (no preceding operand)", 9)
      refuse("(?[\\d&])", "expected operand after operator in extended character class", 7)
      refuse("(?[ \\d - ])", "expected operand after operator in extended character class", 10)
      refuse("(?[ ! ])", "expected operand after operator in extended character class", 7)
      refuse("(?[(\\d&)])", "expected operand after operator in extended character class", 8)
      refuse("(?[\\d!\\w])", "unexpected expression in extended character class (no preceding operator)", 6)
      refuse("(?[ \\n \\t ])", "unexpected expression in extended character class (no preceding operator)", 9)
      refuse("(?[ \\d \\x41 ])", "unexpected expression in extended character class (no preceding operator)", 11)
      refuse("(?[ \\n [\\d] ])", "unexpected expression in extended character class (no preceding operator)", 8)
      refuse("(?[ \\n (\\t) ])", "unexpected expression in extended character class (no preceding operator)", 8)
      refuse("(?[ \\d [:alpha:] ])", "unexpected expression in extended character class (no preceding operator)", 16)
    end

    it_satisfies "REGEX-R1-errors", "refuses unbalanced brackets, empty expressions and literals at PCRE2's offsets" do
      refuse("(?[", "missing terminating ] for character class", 3)
      refuse("(?[])", "empty expression in extended character class", 4)
      refuse("(?[ \\d ]", "terminating ] with no following closing parenthesis in (?[...]", 8)
      refuse("(?[ ( \\d ]) )", "missing closing parenthesis", 9)
      refuse("(?[ \\d ) ])", "unmatched closing parenthesis", 8)
      refuse("(?[ [\\d ])", "unmatched closing parenthesis", 10)
      refuse("(?[ é ])", "unexpected character in (?[...]) extended character class", 6)
      refuse("(?[ \\d # ])", "unexpected character in (?[...]) extended character class", 8)
      refuse("(?[ \\Q\\d\\E ])", "unexpected character in (?[...]) extended character class", 7)
    end

    it_satisfies "REGEX-R1-errors", "refuses escapes and POSIX names a class refuses, at PCRE2's offsets" do
      refuse("(?[\\N])", "\\N is not supported in a class", 5)
      refuse("(?[\\B])", "escape sequence is invalid in character class", 5)
      refuse("(?[\\A])", "escape sequence is invalid in character class", 5)
      refuse("(?[ [.a.] ])", "POSIX collating elements are not supported", 9)
      refuse("(?[ [:foo:] ])", "unknown POSIX class name", 11)
      refuse("(?[ [z-a] ])", "range out of order in character class", 8)
      refuse("(?[ \\x{110000} ])", "character code point value in \\x{} or \\o{} is too large", 13)
      refuse("(?[ \\x{d800} ])", "disallowed Unicode code point (>= 0xd800 && <= 0xdfff)", 11)
      refuse("(?[ \\p{Foo} ])", "unknown property after \\P or \\p", 11)
    end
  end

  describe "nesting" do
    context "at the boundary: 15 levels, the class and 14 inside it" do
      it_satisfies "REGEX-R1-extended-classes", "accepts 14 parentheses, or 13 and a nested class" do
        Mica::Regex::Parser::MAX_EXTENDED_CLASS_DEPTH.should eq(15_u8)
        members(nested(14, "\\d"), ['1', 'a']).should eq("1")
        members(nested(13, "[a]"), ['1', 'a']).should eq("a")
        members(nested(0, "[a]"), ['1', 'a']).should eq("a")
        # A closed group gives its level back: 15 groups side by side, and
        # 13 levels again after them.
        members("(?[" + Array.new(15, "(\\d)").join(" + ") + "])", ['1', 'a']).should eq("1")
        members("(?[ (\\d) + " + nested(13, "[a]")[3..-3] + " ])", ['1', 'a']).should eq("1a")
      end
    end

    context "just past the boundary: a 16th level" do
      it_satisfies "REGEX-R1-errors", "refuses a 15th parenthesis or a class inside 14, at its byte" do
        refuse(nested(15, "\\d"), "extended character class nesting is too deep", 17)
        refuse(nested(14, "[a]"), "extended character class nesting is too deep", 17)
      end
    end
  end

  describe "max_class_ranges" do
    context "at the boundary: a result, an operand and an intermediate set of exactly max_class_ranges" do
      it_satisfies "REGEX-R1-limits", "compiles when every set has at most max_class_ranges ranges" do
        check("(?[ [ace] + [gik] ])", CompileLimits.custom(max_class_ranges: 6)).capture_count.should eq(0)
        check("(?[ ![a] ])", CompileLimits.custom(max_class_ranges: 2)).capture_count.should eq(0)
        check("(?[ ([ace] + [gik]) & [a] ])", CompileLimits.custom(max_class_ranges: 6)).capture_count.should eq(0)
        check("(?[ [a-f] - [b] - [d] ])", CompileLimits.custom(max_class_ranges: 3)).capture_count.should eq(0)
        check("(?[ [a] ])", CompileLimits.custom(max_class_ranges: 1)).capture_count.should eq(0)
      end
    end

    context "just past the boundary: one range more than max_class_ranges" do
      it_satisfies "REGEX-R1-limits", "refuses a result, an operand or an intermediate set one range over, naming max_class_ranges" do
        error = class_limit_error("(?[ [ace] + [gik] ])", CompileLimits.custom(max_class_ranges: 5))
        error.limit_name.should eq("max_class_ranges")
        error.limit_value.should eq(5)
        error.byte_offset.should eq(0)
        error.message.should eq("A class of 6 ranges exceeds max_class_ranges (5) (byte 0)")

        error = class_limit_error("(?[ ![a] ])", CompileLimits.custom(max_class_ranges: 1))
        error.message.should eq("A class of 2 ranges exceeds max_class_ranges (1) (byte 0)")

        # The intersection is one range, but the union before it is six.
        error = class_limit_error("(?[ ([ace] + [gik]) & [a] ])", CompileLimits.custom(max_class_ranges: 5))
        error.message.should eq("A class of 6 ranges exceeds max_class_ranges (5) (byte 0)")

        # An operand is held on its own, at its own byte.
        error = class_limit_error("x(?[ [ace] & [a] ])", CompileLimits.custom(max_class_ranges: 2))
        error.limit_name.should eq("max_class_ranges")
        error.byte_offset.should eq(5)

        class_limit_error("(?[ [a-f] - [b] - [d] ])", CompileLimits.custom(max_class_ranges: 2))
          .message.should eq("A class of 3 ranges exceeds max_class_ranges (2) (byte 0)")
      end
    end
  end
end
