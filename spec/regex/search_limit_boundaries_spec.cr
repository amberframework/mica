require "../spec_helper"

# Boundary tables for the limits on one search call: the start byte of
# `match_at_byte_index`, the `timeout:` deadline, the work allowance
# (`SearchLimits#work_ceiling`, `#work_per_byte`, `#work_per_state` and
# `#base_work`), `#max_output_bytes`, and the cache pool's `max_bytes` and
# `max_cache_bytes`. Each limit gets its smallest and largest accepted
# value, and one step outside each refused with the exact error. Work
# totals are measured on the Pike VM, whose operation count does not
# depend on what the lazy-DFA caches hold.

private alias SearchLimits = Mica::Regex::SearchLimits
private alias SearchLimitError = Mica::Regex::SearchLimitError
private alias CachePool = Mica::Regex::CachePool

private TRUSTED = Mica::Regex::CompileLimits::TRUSTED_PATTERN
private REQUEST = SearchLimits::REQUEST
private NONE    = Mica::Regex::MatchOptions::None

private WORK_PATTERN  = "(?:a|b)*c"
private WORK_HAYSTACK = "ab" * 100 + "c"

private def expression(source : String) : Mica::Regex::Expression
  Mica::Regex::Expression.new(source, compile_limits: TRUSTED)
end

# The span the Pike VM finds for *program* over *haystack* under
# *limits*, on its own pool.
private def pike_span(program : Mica::Regex::Program, haystack : String, limits : SearchLimits,
                      pool : CachePool = CachePool.new) : Array(Int64)?
  searcher = Mica::Regex::Searcher.new(program, haystack, limits, nil, Mica::Regex::Engine::PikeVM, pool)
  searcher.find(0, NONE, false).try(&.to_a)
ensure
  searcher.try(&.finish)
end

# The operations the Pike VM takes to find *program* in *haystack*, a
# match of the whole haystack.
private def work_total(program : Mica::Regex::Program, haystack : String = WORK_HAYSTACK) : Int64
  unlimited = SearchLimits.custom(work_ceiling: Int64::MAX // 2, work_per_byte: 1_000_000_i64)
  searcher = Mica::Regex::Searcher.new(program, haystack, unlimited, nil, Mica::Regex::Engine::PikeVM, CachePool.new)
  searcher.find(0, NONE, false).should eq(Slice[0_i64, haystack.bytesize.to_i64])
  searcher.meter.operations
ensure
  searcher.try(&.finish)
end

private def work_refusal(program : Mica::Regex::Program, limits : SearchLimits, total : Int64,
                         haystack : String = WORK_HAYSTACK) : SearchLimitError
  allowance = limits.max_work(program.state_count, haystack.bytesize.to_i64)
  allowance.should eq(total - 1)
  error = expect_raises(SearchLimitError, "A search of #{total} operations exceeds max_work (#{total - 1})") do
    pike_span(program, haystack, limits)
  end
  error.limit_name.should eq("max_work")
  error.limit_value.should eq(total - 1)
  error
end

describe Mica::Regex::Expression do
  describe "#match_at_byte_index start" do
    context "at the boundary: byte 0 and the haystack's bytesize" do
      it_satisfies "REGEX-R2-api", "matches at byte 0 and at the end of the haystack" do
        empty = expression("")
        empty.match_at_byte_index("ab", 0, limits: REQUEST).try { |found| {found.byte_begin, found.byte_end} }.should eq({0, 0})
        empty.match_at_byte_index("ab", 2, limits: REQUEST).try { |found| {found.byte_begin, found.byte_end} }.should eq({2, 2})
        empty.match_at_byte_index("", 0, limits: REQUEST).try { |found| {found.byte_begin, found.byte_end} }.should eq({0, 0})
        # Both ends of a two-byte character are character boundaries.
        empty.match_at_byte_index("é", 2, limits: REQUEST).try { |found| {found.byte_begin, found.byte_end} }.should eq({2, 2})
        expression("b").match_at_byte_index("ab", 1, limits: REQUEST).try { |found| {found.byte_begin, found.byte_end} }.should eq({1, 2})
      end
    end

    context "just past the boundary: byte -1, a byte inside a character, and bytesize + 1" do
      it_satisfies "REGEX-R2-api", "refuses a negative or mid-character start and finds nothing past the end" do
        empty = expression("")
        expect_raises(ArgumentError, "Negative byte index: -1") { empty.match_at_byte_index("ab", -1, limits: REQUEST) }
        expect_raises(ArgumentError, "Byte index 1 is inside a UTF-8 character") do
          empty.match_at_byte_index("é", 1, limits: REQUEST)
        end
        empty.match_at_byte_index("ab", 3, limits: REQUEST).should be_nil
        empty.match_at_byte_index("", 1, limits: REQUEST).should be_nil
        empty.match_at_byte_index("ab", Int32::MAX, limits: REQUEST).should be_nil
        empty.matches_at_byte_index?("ab", 3, limits: REQUEST).should be_false
      end
    end
  end

  describe "timeout:" do
    context "at the boundary: 1 nanosecond, Time::Span::MAX and no timeout" do
      it_satisfies "REGEX-R2-limits", "searches under the smallest positive timeout, the largest and none" do
        # A search of fewer than CLOCK_INTERVAL operations reads the clock
        # only at the start, where a positive timeout has not passed.
        target = expression("a")
        target.match("a", limits: REQUEST, timeout: 1.nanosecond).try(&.[0]).should eq("a")
        target.match("a", limits: REQUEST, timeout: Time::Span::MAX).try(&.[0]).should eq("a")
        target.match("a", limits: REQUEST, timeout: nil).try(&.[0]).should eq("a")
        # A search long enough to reach clock checkpoints does not overflow
        # comparing the elapsed time with the largest span.
        long = "a" * 200_000
        expression("a*b|a").matches?(long, limits: REQUEST, timeout: Time::Span::MAX).should be_true
      end
    end

    context "just past the boundary: zero and -1 nanosecond" do
      it_satisfies "REGEX-R2-limits", "fails a zero or negative timeout before reading the haystack" do
        target = expression("a")
        {Time::Span.zero, -1.nanosecond}.each do |timeout|
          error = expect_raises(Mica::DeadlineExceededError, "Deadline exceeded: ") do
            target.match("a", limits: REQUEST, timeout: timeout)
          end
          error.byte_offset.should eq(0)
          # Invalid UTF-8 would be refused if the haystack were read first.
          expect_raises(Mica::DeadlineExceededError) do
            target.match(String.new(Bytes[0xFF]), limits: REQUEST, timeout: timeout)
          end
        end
      end
    end
  end

  describe "SearchLimits#work_ceiling" do
    context "at the boundary: a ceiling of 0, and a ceiling of exactly a search's work" do
      it_satisfies "REGEX-R2-limits", "builds a ceiling of 0 and finds the match under a ceiling of exactly its work" do
        zero = SearchLimits.custom(work_ceiling: 0_i64)
        zero.work_ceiling.should eq(0)
        zero.max_work(100, 1_000_i64).should eq(0)

        program = expression(WORK_PATTERN).program
        total = work_total(program)
        limits = SearchLimits.custom(work_ceiling: total, work_per_byte: 1_000_000_i64)
        pike_span(program, WORK_HAYSTACK, limits).should eq([0, WORK_HAYSTACK.bytesize])
      end
    end

    context "just past the boundary: -1, 0 for a search, and one operation under a search's work" do
      it_satisfies "REGEX-R2-limits", "refuses a ceiling of -1 and stops a search at a ceiling one operation short" do
        expect_raises(ArgumentError, "work_ceiling must not be negative") { SearchLimits.custom(work_ceiling: -1_i64) }

        error = expect_raises(SearchLimitError, "exceeds max_work (0)") do
          expression("a").match("a", limits: SearchLimits.custom(work_ceiling: 0_i64))
        end
        error.limit_name.should eq("max_work")
        error.limit_value.should eq(0)

        program = expression(WORK_PATTERN).program
        total = work_total(program)
        work_refusal(program, SearchLimits.custom(work_ceiling: total - 1, work_per_byte: 1_000_000_i64), total)
      end
    end
  end

  describe "SearchLimits#work_per_byte, #work_per_state and #base_work" do
    context "at the boundary: each term alone, and the formula equal to a search's work" do
      it_satisfies "REGEX-R2-limits", "finds the match when the allowance formula gives exactly its work" do
        program = expression(WORK_PATTERN).program
        total = work_total(program)
        bytes = WORK_HAYSTACK.bytesize.to_i64
        states = program.state_count.to_i64
        ceiling = Int64::MAX // 2

        list_of_limits = [
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 0_i64, work_per_state: 0_i64, base_work: total),
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 1_i64, work_per_state: 0_i64, base_work: total - bytes),
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 0_i64, work_per_state: 1_i64, base_work: total - states),
        ]
        list_of_limits.each do |limits|
          limits.max_work(program.state_count, bytes).should eq(total)
          pike_span(program, WORK_HAYSTACK, limits).should eq([0, bytes])
        end

        # On a one-byte haystack the meter's first checkpoint (set from the
        # base terms, before the haystack's bytes raise the allowance) is
        # one charge below the full allowance, so the search's last charge
        # lands exactly on the allowance when the meter first checks it.
        single = expression("a").program
        single_total = work_total(single, "a")
        limits = SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 1_i64, work_per_state: 0_i64,
          base_work: single_total - 1)
        limits.max_work(single.state_count, 1_i64).should eq(single_total)
        pike_span(single, "a", limits).should eq([0, 1])
      end
    end

    context "just past the boundary: -1 for each, and the formula one operation short" do
      it_satisfies "REGEX-R2-limits", "refuses negative terms and stops a search when the formula is one operation short" do
        expect_raises(ArgumentError, "work_per_byte must not be negative") { SearchLimits.custom(work_per_byte: -1_i64) }
        expect_raises(ArgumentError, "work_per_state must not be negative") { SearchLimits.custom(work_per_state: -1_i64) }
        expect_raises(ArgumentError, "base_work must not be negative") { SearchLimits.custom(base_work: -1_i64) }

        program = expression(WORK_PATTERN).program
        total = work_total(program)
        bytes = WORK_HAYSTACK.bytesize.to_i64
        states = program.state_count.to_i64
        ceiling = Int64::MAX // 2
        work_refusal(program,
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 0_i64, work_per_state: 0_i64, base_work: total - 1), total)
        work_refusal(program,
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 1_i64, work_per_state: 0_i64, base_work: total - bytes - 1),
          total)
        work_refusal(program,
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 0_i64, work_per_state: 1_i64, base_work: total - states - 1),
          total)

        single = expression("a").program
        single_total = work_total(single, "a")
        work_refusal(single,
          SearchLimits.custom(work_ceiling: ceiling, work_per_byte: 1_i64, work_per_state: 0_i64, base_work: single_total - 2),
          single_total, "a")
      end
    end
  end

  describe "SearchLimits#max_output_bytes" do
    context "at the boundary: 0, and an output of exactly the limit" do
      it_satisfies "REGEX-R2-limits", "builds outputs of exactly max_output_bytes with gsub, sub and split" do
        target = expression("a")
        target.gsub("", "b", limits: SearchLimits.custom(max_output_bytes: 0_i64)).should eq("")
        target.gsub("aa", "", limits: SearchLimits.custom(max_output_bytes: 0_i64)).should eq("")
        target.gsub("aa", "bb", limits: SearchLimits.custom(max_output_bytes: 4_i64)).should eq("bbbb")
        target.sub("aa", "bb", limits: SearchLimits.custom(max_output_bytes: 3_i64)).should eq("bba")
        expression(",").split("ab,cd", limits: SearchLimits.custom(max_output_bytes: 4_i64)).should eq(["ab", "cd"])
      end
    end

    context "just past the boundary: -1, and an output one byte over the limit" do
      it_satisfies "REGEX-R2-limits", "refuses a limit of -1 and an output one byte over max_output_bytes" do
        expect_raises(ArgumentError, "max_output_bytes must not be negative") do
          SearchLimits.custom(max_output_bytes: -1_i64)
        end

        target = expression("a")
        error = expect_raises(SearchLimitError, "An output of 1 bytes exceeds max_output_bytes (0) (byte 0)") do
          target.gsub("a", "b", limits: SearchLimits.custom(max_output_bytes: 0_i64))
        end
        error.limit_name.should eq("max_output_bytes")
        error.limit_value.should eq(0)
        expect_raises(SearchLimitError, "An output of 4 bytes exceeds max_output_bytes (3) (byte 0)") do
          target.gsub("aa", "bb", limits: SearchLimits.custom(max_output_bytes: 3_i64))
        end
        expect_raises(SearchLimitError, "An output of 3 bytes exceeds max_output_bytes (2) (byte 0)") do
          target.sub("aa", "bb", limits: SearchLimits.custom(max_output_bytes: 2_i64))
        end
        expect_raises(SearchLimitError, "An output of 4 bytes exceeds max_output_bytes (3) (byte 0)") do
          expression(",").split("ab,cd", limits: SearchLimits.custom(max_output_bytes: 3_i64))
        end
      end
    end
  end
end

describe Mica::Regex::CachePool do
  describe "max_bytes" do
    context "at the boundary: 1 byte, and exactly one Pike VM workspace" do
      it_satisfies "REGEX-R3-cache-pool", "builds a 1-byte pool and admits a workspace of exactly max_bytes" do
        CachePool.new(max_bytes: 1_i64).max_bytes.should eq(1)
        program = expression("[a-c]{20}d").program
        charge = Mica::Regex::PikeVM.workspace_charge(program, captures: false)
        haystack = "abc" * 7 + "d"
        pool = CachePool.new(max_bytes: charge)
        pike_span(program, haystack, REQUEST, pool).should eq([1, haystack.bytesize])
        pool.reserved_bytes.should eq(0)
      end
    end

    context "just past the boundary: 0, and a pool one byte short of a workspace" do
      it_satisfies "REGEX-R3-cache-pool", "refuses max_bytes of 0 and a workspace one byte over max_bytes" do
        expect_raises(ArgumentError, "max_bytes must be positive") { CachePool.new(max_bytes: 0_i64) }
        before = CachePool.default
        expect_raises(ArgumentError, "max_bytes must be positive") { Mica::Regex.configure_cache_pool(max_bytes: 0_i64) }
        CachePool.default.should be(before)

        program = expression("[a-c]{20}d").program
        charge = Mica::Regex::PikeVM.workspace_charge(program, captures: false)
        pool = CachePool.new(max_bytes: charge - 1)
        error = expect_raises(SearchLimitError, "of #{charge} bytes, with 0 bytes of the pool held, " \
                                                "exceeds cache_pool_max_bytes (#{charge - 1})") do
          pike_span(program, "abc" * 7 + "d", REQUEST, pool)
        end
        error.limit_name.should eq("cache_pool_max_bytes")
        error.limit_value.should eq(charge - 1)
        pool.reserved_bytes.should eq(0)
      end
    end
  end

  describe "max_cache_bytes" do
    context "at the boundary: 1 byte, and a cache of exactly the default ceiling" do
      it_satisfies "REGEX-R3-cache-pool", "covers a cache of exactly max_cache_bytes" do
        tiny = CachePool.new(max_cache_bytes: 1_i64)
        tiny.max_cache_bytes.should eq(1)
        reservation = Mica::Regex::CacheReservation.new(tiny)
        reservation.cover(1_i64, step: 1_i64, ceiling: tiny.max_cache_bytes).should be_true
        reservation.bytes.should eq(1)

        pool = CachePool.new
        ceiling = pool.max_cache_bytes
        ceiling.should eq(CachePool::DEFAULT_MAX_CACHE_BYTES)
        reservation = Mica::Regex::CacheReservation.new(pool)
        reservation.cover(ceiling, ceiling: ceiling).should be_true
        reservation.bytes.should eq(ceiling)
        pool.reserved_bytes.should eq(ceiling)
        reservation.release_all
      end
    end

    context "just past the boundary: 0, and one byte over the ceiling" do
      it_satisfies "REGEX-R3-cache-pool", "refuses max_cache_bytes of 0 and a cache one byte over the ceiling" do
        expect_raises(ArgumentError, "max_cache_bytes must be positive") { CachePool.new(max_cache_bytes: 0_i64) }
        before = CachePool.default
        expect_raises(ArgumentError, "max_cache_bytes must be positive") do
          Mica::Regex.configure_cache_pool(max_bytes: CachePool::DEFAULT_MAX_BYTES, max_cache_bytes: 0_i64)
        end
        CachePool.default.should be(before)

        tiny = CachePool.new(max_cache_bytes: 1_i64)
        reservation = Mica::Regex::CacheReservation.new(tiny)
        reservation.cover(2_i64, step: 1_i64, ceiling: tiny.max_cache_bytes).should be_false
        tiny.reserved_bytes.should eq(0)

        pool = CachePool.new
        ceiling = pool.max_cache_bytes
        reservation = Mica::Regex::CacheReservation.new(pool)
        reservation.cover(ceiling + 1, ceiling: ceiling).should be_false
        reservation.bytes.should eq(0)
        pool.reserved_bytes.should eq(0)
        # A cache already at the ceiling cannot grow one byte more.
        reservation.cover(ceiling, ceiling: ceiling).should be_true
        reservation.cover(ceiling + 1, ceiling: ceiling).should be_false
        reservation.bytes.should eq(ceiling)
        reservation.release_all
        pool.reserved_bytes.should eq(0)

        # A search whose lazy-DFA cache cannot grow within the ceiling runs
        # on the Pike VM instead, with the same span. (The pattern is not
        # one-pass, so its search uses the lazy DFAs.)
        program = expression("[a-c]*[a-c]d").program
        roomy = Mica::Regex::Searcher.new(program, "xxabcabd", REQUEST, nil, Mica::Regex::Engine::Auto, CachePool.new)
        roomy.find(0, NONE, false).try(&.to_a).should eq([2, 8])
        roomy.dfa_gave_up?.should be_false
        roomy.finish
        capped = Mica::Regex::Searcher.new(program, "xxabcabd", REQUEST, nil, Mica::Regex::Engine::Auto,
          CachePool.new(max_cache_bytes: 1_i64))
        capped.find(0, NONE, false).try(&.to_a).should eq([2, 8])
        capped.dfa_gave_up?.should be_true
        capped.last_path.should eq(Mica::Regex::Searcher::Path::PikeVM)
        capped.finish
      end
    end
  end
end
