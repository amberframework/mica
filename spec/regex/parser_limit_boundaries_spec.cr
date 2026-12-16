require "../spec_helper"

# Boundary tables for the limits the Crystal-dialect parser enforces: the
# pattern length, group nesting and capture count of `CompileLimits`, and
# PCRE2's own fixed limits (group names of at most 128 bytes, at most
# 10,000 named groups, `{n,m}` counts of at most 65,535 and group numbers
# of at most 65,535; PCRE2 pcre2pattern "Repetition", "Subpatterns" and
# "Named subpatterns"). Each limit gets its smallest and largest accepted
# value, and one step outside each refused with the exact error.

private alias CompileLimits = Mica::Regex::CompileLimits
private alias CompileLimitError = Mica::Regex::CompileLimitError

private TRUSTED   = CompileLimits::TRUSTED_PATTERN
private UNTRUSTED = CompileLimits::UNTRUSTED_PATTERN
private SEARCH    = Mica::Regex::SearchLimits::REQUEST

private def check(pattern : String, limits : CompileLimits) : Mica::Regex::Syntax::Report
  Mica::Regex::Syntax.check(pattern, dialect: :crystal, compile_limits: limits)
end

private def compile_limit_error(pattern : String, limits : CompileLimits, message : String) : CompileLimitError
  expect_raises(CompileLimitError, message) { check(pattern, limits) }
end

private def syntax_error(pattern : String, limits : CompileLimits, message : String) : Mica::Regex::SyntaxError
  expect_raises(Mica::Regex::SyntaxError, message) { check(pattern, limits) }
end

private def nested(depth : Int32) : String
  "(?:" * depth + "a" + ")" * depth
end

private def named_groups(count : Int32) : String
  String.build do |io|
    1.upto(count) { |index| io << "(?<g" << index.to_s.rjust(5, '0') << ">)" }
  end
end

# Room for every limit except the one a spec is about.
private def roomy_limits(max_captures : Int32 = 65_535) : CompileLimits
  CompileLimits.custom(max_pattern_bytes: 262_144, max_captures: max_captures, max_program_states: 10_000_000_i64,
    max_pike_bytes: 1_i64 << 40, max_compile_bytes: 1_i64 << 32)
end

describe Mica::Regex::Parser do
  describe "max_pattern_bytes" do
    context "at the boundary: 1 byte, and the presets' own values" do
      it_satisfies "REGEX-R1-limits", "accepts a pattern of exactly max_pattern_bytes" do
        check("a", CompileLimits.custom(max_pattern_bytes: 1)).capture_count.should eq(0)
        check("a" * 4096, UNTRUSTED).state_estimate.should be > 4096
        check("a" * 65_536, TRUSTED).state_estimate.should be > 65_536
        # Bytes, not characters: 2,048 two-byte characters fill 4,096.
        check("é" * 2048, UNTRUSTED).capture_count.should eq(0)
      end
    end

    context "just past the boundary: 0, and one byte over each preset" do
      it_satisfies "REGEX-R1-limits", "refuses a limit of 0 and a pattern one byte over max_pattern_bytes" do
        expect_raises(ArgumentError, "max_pattern_bytes must be positive") { CompileLimits.custom(max_pattern_bytes: 0) }

        error = compile_limit_error("aa", CompileLimits.custom(max_pattern_bytes: 1),
          "A pattern of 2 bytes exceeds max_pattern_bytes (1) (byte 0)")
        error.limit_name.should eq("max_pattern_bytes")
        error.limit_value.should eq(1)

        error = compile_limit_error("a" * 4097, UNTRUSTED, "A pattern of 4097 bytes exceeds max_pattern_bytes (4096) (byte 0)")
        error.limit_value.should eq(4096)
        compile_limit_error("é" * 2048 + "a", UNTRUSTED, "A pattern of 4097 bytes exceeds max_pattern_bytes (4096) (byte 0)")
        error = compile_limit_error("a" * 65_537, TRUSTED,
          "A pattern of 65537 bytes exceeds max_pattern_bytes (65536) (byte 0)")
        error.limit_value.should eq(65_536)
      end
    end
  end

  describe "max_nest_depth" do
    context "at the boundary: 1, 64 (UNTRUSTED_PATTERN) and 250 (TRUSTED_PATTERN)" do
      it_satisfies "REGEX-R1-limits", "accepts groups nested exactly max_nest_depth deep" do
        check("(a)", CompileLimits.custom(max_nest_depth: 1)).capture_count.should eq(1)
        check("(a)(b)", CompileLimits.custom(max_nest_depth: 1)).capture_count.should eq(2)
        check(nested(64), UNTRUSTED).capture_count.should eq(0)
        check(nested(250), TRUSTED).capture_count.should eq(0)
      end
    end

    context "just past the boundary: 0, and one level deeper than each limit" do
      it_satisfies "REGEX-R1-limits", "refuses a limit of 0 and the group one level past max_nest_depth" do
        expect_raises(ArgumentError, "max_nest_depth must be positive") { CompileLimits.custom(max_nest_depth: 0) }

        error = compile_limit_error("((a))", CompileLimits.custom(max_nest_depth: 1),
          "Group nesting of 2 exceeds max_nest_depth (1) (byte 1)")
        error.limit_name.should eq("max_nest_depth")
        error.limit_value.should eq(1)

        # The 65th `(?:` starts at byte 64 * 3.
        error = compile_limit_error(nested(65), UNTRUSTED, "Group nesting of 65 exceeds max_nest_depth (64) (byte 192)")
        error.byte_offset.should eq(192)
        compile_limit_error(nested(251), TRUSTED, "Group nesting of 251 exceeds max_nest_depth (250) (byte 750)")
      end
    end
  end

  describe "max_captures" do
    context "at the boundary: 1, 64 (UNTRUSTED_PATTERN), 1,024 (TRUSTED_PATTERN) and 65,535" do
      it_satisfies "REGEX-R1-limits", "accepts exactly max_captures capturing groups" do
        check("(a)", CompileLimits.custom(max_captures: 1)).capture_count.should eq(1)
        # Non-capturing groups take no number.
        check("(a)(?:b)", CompileLimits.custom(max_captures: 1)).capture_count.should eq(1)
        check("(a)" * 64, UNTRUSTED).capture_count.should eq(64)
        check("(a)" * 1024, TRUSTED).capture_count.should eq(1024)
      end
    end

    context "just past the boundary: 0, and one group over each limit" do
      it_satisfies "REGEX-R1-limits", "refuses a limit of 0 and the group one past max_captures" do
        expect_raises(ArgumentError, "max_captures must be positive") { CompileLimits.custom(max_captures: 0) }

        error = compile_limit_error("(a)(b)", CompileLimits.custom(max_captures: 1),
          "Capturing group 2 exceeds max_captures (1) (byte 3)")
        error.limit_name.should eq("max_captures")
        error.limit_value.should eq(1)

        error = compile_limit_error("(a)" * 65, UNTRUSTED, "Capturing group 65 exceeds max_captures (64) (byte 192)")
        error.byte_offset.should eq(192)
        compile_limit_error("(a)" * 1025, TRUSTED, "Capturing group 1025 exceeds max_captures (1024) (byte 3072)")
      end
    end
  end

  describe "MAX_GROUP_NUMBER (PCRE2 pcre2pattern \"Subpatterns\")" do
    context "at the boundary: max_captures of 1 and of 65,535" do
      it_satisfies "REGEX-R1-limits", "builds limits up to MAX_GROUP_NUMBER captures and numbers that many groups" do
        CompileLimits::MAX_GROUP_NUMBER.should eq(65_535)
        CompileLimits.custom(max_captures: 1).max_captures.should eq(1)
        CompileLimits.custom(max_captures: 65_535).max_captures.should eq(65_535)
        check("()" * 65_535, roomy_limits).capture_count.should eq(65_535)
      end
    end

    context "just past the boundary: max_captures of 0 and of 65,536" do
      it_satisfies "REGEX-R1-limits", "refuses max_captures of 0 and of MAX_GROUP_NUMBER + 1" do
        expect_raises(ArgumentError, "max_captures must be positive") { CompileLimits.custom(max_captures: 0) }
        expect_raises(ArgumentError, "max_captures must be at most 65535") { CompileLimits.custom(max_captures: 65_536) }
        # So group 65,536 is refused by max_captures, never numbered.
        compile_limit_error("()" * 65_536, roomy_limits,
          "Capturing group 65536 exceeds max_captures (65535) (byte 131070)")
      end
    end
  end

  describe "group name length (PCRE2 MAX_NAME_SIZE, 128 code units)" do
    context "at the boundary: 1 byte and 128 bytes" do
      it_satisfies "REGEX-R1-groups", "accepts group names of 1 to 128 bytes" do
        check("(?<a>x)", TRUSTED).list_of_group_names.map(&.group_name).should eq(["a"])
        long_name = "n" * 128
        check("(?<#{long_name}>x)", TRUSTED).list_of_group_names.map(&.group_name).should eq([long_name])
        check("(?P<#{long_name}>x)", TRUSTED).list_of_group_names.map(&.group_name).should eq([long_name])
        check("(?'#{long_name}'x)", TRUSTED).list_of_group_names.map(&.group_name).should eq([long_name])
        # The limit counts bytes: 64 two-byte letters fill it.
        wide_name = "é" * 64
        check("(?<#{wide_name}>x)", TRUSTED).list_of_group_names.map(&.group_name).should eq([wide_name])
      end
    end

    context "just past the boundary: an empty name and a 129-byte name" do
      it_satisfies "REGEX-R1-groups", "refuses an empty group name and one a byte over 128 bytes" do
        syntax_error("(?<>x)", TRUSTED, "subpattern name expected (byte 3)")
        syntax_error("(?<#{"n" * 129}>x)", TRUSTED, "subpattern name is too long (maximum 128 code units) (byte 132)")
        syntax_error("(?P<#{"n" * 129}>x)", TRUSTED, "subpattern name is too long (maximum 128 code units) (byte 133)")
        syntax_error("(?<#{"é" * 64}n>x)", TRUSTED, "subpattern name is too long (maximum 128 code units) (byte 132)")
        syntax_error("(?<#{"é" * 65}>x)", TRUSTED, "subpattern name is too long (maximum 128 code units) (byte 133)")
      end
    end
  end

  describe "named group count (PCRE2 MAX_NAME_COUNT, 10,000)" do
    context "at the boundary: no named group, one, and 10,000" do
      it_satisfies "REGEX-R1-groups", "accepts up to 10,000 named groups" do
        check("()", TRUSTED).list_of_group_names.should be_empty
        check("(?<g1>)", TRUSTED).list_of_group_names.size.should eq(1)
        report = check(named_groups(10_000), roomy_limits)
        report.list_of_group_names.size.should eq(10_000)
        report.list_of_group_names.last.group_name.should eq("g10000")
      end
    end

    context "just past the boundary: 10,001 named groups" do
      it_satisfies "REGEX-R1-groups", "refuses the 10,001st named group" do
        # Each group is 11 bytes; the error points past the 10,001st name's
        # `>`, at byte 10,000 * 11 + 10.
        error = syntax_error(named_groups(10_001), roomy_limits,
          "too many named subpatterns (maximum 10000) (byte 110010)")
        error.should_not be_a(CompileLimitError)
      end
    end
  end

  describe "{n,m} counts (PCRE2 MAX_REPEAT_COUNT, 65,535)" do
    context "at the boundary: counts of 0 and of 65,535" do
      it_satisfies "REGEX-R1-quantifiers", "reads counts from 0 to 65,535" do
        {"\\Aa{0}\\z", "\\Aa{0,0}\\z", "\\Aa{,0}\\z"}.each do |source|
          expression = Mica::Regex::Expression.new(source, compile_limits: TRUSTED)
          expression.matches?("", limits: SEARCH).should be_true
          expression.matches?("a", limits: SEARCH).should be_false
        end

        exact = Mica::Regex::Expression.new("\\Aa{65535}\\z", compile_limits: TRUSTED)
        exact.matches?("a" * 65_535, limits: SEARCH).should be_true
        exact.matches?("a" * 65_534, limits: SEARCH).should be_false
        exact.matches?("a" * 65_536, limits: SEARCH).should be_false
        {"\\Aa{0,65535}\\z", "\\Aa{,65535}\\z"}.each do |source|
          expression = Mica::Regex::Expression.new(source, compile_limits: TRUSTED)
          expression.matches?("a" * 65_535, limits: SEARCH).should be_true
          expression.matches?("a" * 65_536, limits: SEARCH).should be_false
        end
        check("a{65535,}", TRUSTED).capture_count.should eq(0)
      end
    end

    context "just past the boundary: -1 and 65,536" do
      it_satisfies "REGEX-R1-quantifiers", "reads {-1} as literal text and refuses a count of 65,536" do
        # PCRE2 does not read `{-1}` as a quantifier, so it is literal text.
        literal = Mica::Regex::Expression.new("\\Aa{-1}\\z", compile_limits: TRUSTED)
        literal.matches?("a{-1}", limits: SEARCH).should be_true
        literal.matches?("", limits: SEARCH).should be_false

        syntax_error("a{65536}", TRUSTED, "number too big in {} quantifier (byte 7)")
        syntax_error("a{0,65536}", TRUSTED, "number too big in {} quantifier (byte 9)")
        syntax_error("a{,65536}", TRUSTED, "number too big in {} quantifier (byte 8)")
        syntax_error("a{65536,}", TRUSTED, "number too big in {} quantifier (byte 7)")
      end
    end
  end
end
