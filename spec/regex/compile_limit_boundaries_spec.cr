require "../spec_helper"

# Boundary tables for the limits that bound what compiling one pattern may
# build: `CompileLimits#max_class_ranges`, `#max_program_states`,
# `#max_pike_bytes` and `#max_compile_bytes`, and the compile work budget
# (`Syntax::COMPILE_WORK_BUDGET`). Each limit is set to the exact total a
# compile needs (measured, not guessed), which must succeed, and to one
# less, which must be refused with the exact error; a limit of 0 is
# refused when the limits are built.

private alias CompileLimits = Mica::Regex::CompileLimits
private alias CompileLimitError = Mica::Regex::CompileLimitError

private TRUSTED   = CompileLimits::TRUSTED_PATTERN
private UNTRUSTED = CompileLimits::UNTRUSTED_PATTERN

private def check(pattern : String, limits : CompileLimits, meter : Mica::Core::WorkMeter? = nil) : Mica::Regex::Syntax::Report
  Mica::Regex::Syntax.check(pattern, dialect: :crystal, compile_limits: limits, meter: meter)
end

private def compile(pattern : String, limits : CompileLimits) : Mica::Regex::Expression
  Mica::Regex::Expression.new(pattern, compile_limits: limits)
end

# A meter that allows exactly *operations* operations, whatever the
# pattern's length.
private def meter_of(operations : Int64) : Mica::Core::WorkMeter
  Mica::Core::WorkMeter.new(Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations))
end

# The compile work *pattern* takes, measured after one warm-up check (class
# lowering keeps memos of the property classes it has built, so the first
# check of a property can cost more than later ones).
private def compile_work(pattern : String) : Int64
  check(pattern, TRUSTED)
  meter = meter_of(Int64::MAX // 2)
  check(pattern, TRUSTED, meter)
  meter.operations
end

# The Pike VM workspace `check_pike_bytes` charges for *expression*.
private def pike_charge(expression : Mica::Regex::Expression) : Int64
  Mica::Regex::PikeVM.workspace_charge(expression.program, captures: expression.capture_count > 0)
end

# Room for every limit except the one a spec is about.
private ROOMY = CompileLimits.custom(max_pattern_bytes: 65_536, max_class_ranges: 65_536,
  max_program_states: 1_000_000_000_i64, max_pike_bytes: 1_i64 << 40, max_compile_bytes: 1_i64 << 34)

describe Mica::Regex::Syntax do
  describe "max_class_ranges" do
    context "at the boundary: a limit of 1" do
      it_satisfies "REGEX-R1-limits", "accepts a one-range class under a limit of 1" do
        limits = CompileLimits.custom(max_class_ranges: 1)
        check("[a]", limits).capture_count.should eq(0)
        check("[a-z]", limits).capture_count.should eq(0)
        check("[\\x{0}-\\x{10FFFF}]", limits).capture_count.should eq(0)
      end
    end

    context "just past the boundary: a limit of 0, and two ranges under a limit of 1" do
      it_satisfies "REGEX-R1-limits", "refuses a limit of 0 and a two-range class under a limit of 1" do
        expect_raises(ArgumentError, "max_class_ranges must be positive") { CompileLimits.custom(max_class_ranges: 0) }

        limits = CompileLimits.custom(max_class_ranges: 1)
        error = expect_raises(CompileLimitError, "A class of 2 ranges exceeds max_class_ranges (1) (byte 0)") do
          check("[ac]", limits)
        end
        error.limit_name.should eq("max_class_ranges")
        error.limit_value.should eq(1)
        # Case-fold closure counts: `(?i)[a]` is the class [Aa].
        expect_raises(CompileLimitError, "A class of 2 ranges exceeds max_class_ranges (1)") do
          check("(?i)[a]", limits)
        end
      end
    end
  end

  describe "max_program_states" do
    context "at the boundary: the estimate of `a`, and 100,000 (UNTRUSTED_PATTERN)" do
      it_satisfies "REGEX-R1-preflight", "compiles a pattern whose state bound is exactly max_program_states" do
        estimate = check("a", TRUSTED).state_estimate
        limits = CompileLimits.custom(max_program_states: estimate)
        check("a", limits).state_estimate.should eq(estimate)
        compile("a", limits).program.state_count.should be <= estimate

        # Each further `a` adds one state to the bound.
        base = check("a{65535}", TRUSTED).state_estimate
        source = "a{65535}a{#{100_000 - base}}"
        check(source, UNTRUSTED).state_estimate.should eq(100_000)
        compile(source, UNTRUSTED).program.state_count.should be <= 100_000
      end
    end

    context "just past the boundary: 0, and one state over the limit" do
      it_satisfies "REGEX-R1-preflight", "refuses a limit of 0 and a pattern whose bound is one state over" do
        expect_raises(ArgumentError, "max_program_states must be positive") { CompileLimits.custom(max_program_states: 0_i64) }

        estimate = check("a", TRUSTED).state_estimate
        limits = CompileLimits.custom(max_program_states: estimate - 1)
        message = "A program of at least #{estimate} states exceeds max_program_states (#{estimate - 1}) (byte 0)"
        error = expect_raises(CompileLimitError, message) { check("a", limits) }
        error.limit_name.should eq("max_program_states")
        error.limit_value.should eq(estimate - 1)
        expect_raises(CompileLimitError, message) { compile("a", limits) }

        base = check("a{65535}", TRUSTED).state_estimate
        source = "a{65535}a{#{100_001 - base}}"
        message = "A program of at least 100001 states exceeds max_program_states (100000)"
        expect_raises(CompileLimitError, message) { check(source, UNTRUSTED) }
        expect_raises(CompileLimitError, message) { compile(source, UNTRUSTED) }
      end
    end
  end

  describe "max_pike_bytes" do
    context "at the boundary: a limit of exactly the workspace's charge" do
      it_satisfies "REGEX-R1-limits", "compiles a program whose Pike VM workspace is exactly max_pike_bytes" do
        CompileLimits.custom(max_pike_bytes: 1_i64).max_pike_bytes.should eq(1)
        {"(a)(b)", "ab"}.each do |source|
          charge = pike_charge(compile(source, TRUSTED))
          compile(source, CompileLimits.custom(max_pike_bytes: charge)).capture_count.should eq(source == "ab" ? 0 : 2)
        end
      end
    end

    context "just past the boundary: 0, and one byte under the workspace's charge" do
      it_satisfies "REGEX-R1-limits", "refuses a limit of 0 and a workspace one byte over max_pike_bytes" do
        expect_raises(ArgumentError, "max_pike_bytes must be positive") { CompileLimits.custom(max_pike_bytes: 0_i64) }

        expect_raises(CompileLimitError, "exceeds max_pike_bytes (1)") do
          compile("a", CompileLimits.custom(max_pike_bytes: 1_i64))
        end

        groups = compile("(a)(b)", TRUSTED)
        charge = pike_charge(groups)
        error = expect_raises(CompileLimitError,
          "A Pike VM workspace of #{charge} bytes (#{groups.program.state_count} states, 6 slots) " \
          "exceeds max_pike_bytes (#{charge - 1}) (byte 0)") do
          compile("(a)(b)", CompileLimits.custom(max_pike_bytes: charge - 1))
        end
        error.limit_name.should eq("max_pike_bytes")
        error.limit_value.should eq(charge - 1)

        spans = compile("ab", TRUSTED)
        charge = pike_charge(spans)
        expect_raises(CompileLimitError,
          "A Pike VM workspace of #{charge} bytes (#{spans.program.state_count} states, no captures) " \
          "exceeds max_pike_bytes (#{charge - 1}) (byte 0)") do
          compile("ab", CompileLimits.custom(max_pike_bytes: charge - 1))
        end
      end
    end
  end

  describe "max_compile_bytes" do
    context "at the boundary: a limit of exactly the ledger's total" do
      it_satisfies "REGEX-R1-ledger", "accepts a compile whose ledger total is exactly max_compile_bytes" do
        total = check("a{3}(b)", TRUSTED).compile_bytes
        check("a{3}(b)", UNTRUSTED).compile_bytes.should eq(total)
        report = check("a{3}(b)", CompileLimits.custom(max_compile_bytes: total))
        report.compile_bytes.should eq(total)
        CompileLimits.custom(max_compile_bytes: 1_i64).max_compile_bytes.should eq(1)
      end
    end

    context "just past the boundary: 0, and one byte under the ledger's total" do
      it_satisfies "REGEX-R1-ledger", "refuses a limit of 0 and a compile one byte over max_compile_bytes" do
        expect_raises(ArgumentError, "max_compile_bytes must be positive") { CompileLimits.custom(max_compile_bytes: 0_i64) }

        total = check("a{3}(b)", TRUSTED).compile_bytes
        error = expect_raises(CompileLimitError, "exceeds max_compile_bytes (#{total - 1})") do
          check("a{3}(b)", CompileLimits.custom(max_compile_bytes: total - 1))
        end
        error.limit_name.should eq("max_compile_bytes")
        error.limit_value.should eq(total - 1)
        error.detail.should start_with("Allocating ")
      end
    end
  end

  describe "the compile work budget" do
    context "at the boundary: a meter of exactly the work a compile takes, and the densest pattern" do
      it_satisfies "REGEX-R1-limits", "compiles within a meter of exactly its work and the default budget" do
        work = compile_work("\\p{L}\\p{N}")
        check("\\p{L}\\p{N}", TRUSTED, meter_of(work)).operations.should eq(work)
        # With no meter, the default budget charges the same work.
        check("\\p{L}\\p{N}", TRUSTED).operations.should eq(work)

        # The densest construct (a class escape, 3 bytes for about 650
        # ranges) repeated to 65,535 bytes stays within the default budget.
        dense = "\\pL" * 21_845
        report = check(dense, ROOMY)
        report.operations.should be <= Mica::Regex::Syntax::COMPILE_WORK_BUDGET.allowance(dense.bytesize.to_i64)
      end
    end

    context "just past the boundary: a meter one operation short" do
      it_satisfies "REGEX-R1-limits", "raises WorkBudgetExceededError under a meter one operation short of the work" do
        work = compile_work("\\p{L}\\p{N}")
        error = expect_raises(Mica::WorkBudgetExceededError, "Work budget exhausted: ") do
          check("\\p{L}\\p{N}", TRUSTED, meter_of(work - 1))
        end
        error.allowance.should eq(work - 1)
        error.operations.should be > work - 1
      end
    end
  end
end
