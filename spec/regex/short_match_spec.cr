require "../spec_helper"
require "./accelerated_complexity_spec"

private LIMITS = Mica::Regex::SearchLimits::TRUSTED_INPUT

private def short_match(source : String) : Mica::Regex::ShortMatch?
  Mica::Regex::Expression.new(source, compile_limits: Mica::Regex::CompileLimits::TRUSTED_PATTERN).program.plan.short_match
end

# Every match of *program* in *haystack*, one call per search (as the
# benchmark adapters and `match_at_byte_index` loops make them), on
# *engine* with *pool*.
private def spans_by_call(program : Mica::Regex::Program, haystack : String, engine : Mica::Regex::Engine,
                          pool : Mica::Regex::CachePool) : Array(Array(Int64))
  list_of_spans = [] of Array(Int64)
  offset = 0
  while offset <= haystack.bytesize
    searcher = Mica::Regex::Searcher.new(program, haystack, LIMITS, nil, engine, pool)
    found = searcher.find(offset, Mica::Regex::MatchOptions::None, false).try(&.to_a)
    searcher.finish
    break unless found
    list_of_spans << found
    offset = found[1] > found[0] ? found[1].to_i32 : found[1].to_i32 + 1
  end
  list_of_spans
end

# English-like text: letters a-z by rough frequency, spaces and an
# occasional `x`, so `[a-q][^u-z]{13}x` matches now and then and its
# unanchored DFA meets many overlapping starts.
private def english_like(size : Int32) : String
  random = Random::PCG32.new(20261118_u64)
  letters = "eeeeeeetttttaaaaoooiiinnnsssrrhhlldcumfpgwybvk"
  String.build do |io|
    size.times do
      roll = random.rand(100)
      io << (roll < 16 ? ' ' : (roll < 17 ? 'x' : letters[random.rand(letters.size)]))
    end
  end
end

private alias HandState = Mica::Regex::Program::State
private alias HandKind = Mica::Regex::Program::StateKind
private alias HandTransition = Mica::Regex::Program::Transition

# A program built state by state, started at state 0, so a spec names
# exactly which bytes its states read.
private def hand_built_program(list_of_states : Array(HandState),
                               list_of_transitions : Array(HandTransition) = [] of HandTransition) : Mica::Regex::Program
  Mica::Regex::Program.new(Mica::Regex::OffHeapList(HandState).copy_of(list_of_states),
    Mica::Regex::OffHeapList(HandTransition).copy_of(list_of_transitions), 0, 0,
    Array(Mica::Regex::Ast::GroupName).new, Mica::Regex::CompileOptions::None, 0_i64)
end

private def match_state : HandState
  HandState.new(HandKind::Match, 0_u8, 0_u8, 0, 0, 0)
end

private def fail_state : HandState
  HandState.new(HandKind::Fail, 0_u8, 0_u8, 0, 0, 0)
end

private def byte_state(low : UInt8, high : UInt8, next_state : Int32) : HandState
  HandState.new(HandKind::ByteRange, low, high, next_state, 0, 0)
end

# A `Sparse` state reading *count* transitions of the program's own list
# (table 0) from *first*.
private def sparse_state(first : Int32, count : Int32) : HandState
  HandState.new(HandKind::Sparse, 0_u8, 0_u8, 0, count, first)
end

# One byte state per range, one after another, then the match state.
private def chain_program(list_of_ranges : Array({UInt8, UInt8})) : Mica::Regex::Program
  list_of_states = list_of_ranges.map_with_index { |(low, high), index| byte_state(low, high, index + 1) }
  list_of_states << match_state
  hand_built_program(list_of_states)
end

# The outside-byte table worked out byte by byte from the ranges a
# fixture's states read, with no pointer or `memset`.
private def expected_outside(list_of_read_ranges : Array(Range(Int32, Int32))) : Array(Bool)
  Array(Bool).new(256) { |byte| list_of_read_ranges.none?(&.includes?(byte)) }
end

private def filled_table(program : Mica::Regex::Program, prefill : Bool) : Array(Bool)
  table = StaticArray(Bool, 256).new(prefill)
  Mica::Regex::ShortMatch.fill_outside_bytes(program, table.to_unsafe)
  table.to_a
end

private def analyzed_table(program : Mica::Regex::Program) : Array(Bool)
  analysis = Mica::Regex::ShortMatch.analyze(program).should_not be_nil
  Array(Bool).new(256) { |byte| analysis.outside?(byte.to_u8) }
end

# Fixtures that read byte ranges at both ends of the table, through byte
# states and through the transitions of a `Sparse` state, each with the
# ranges it reads.
private def list_of_table_fixtures : Array({String, Mica::Regex::Program, Array(Range(Int32, Int32))})
  [
    {"a singleton at 0", chain_program([{0_u8, 0_u8}]), [0..0]},
    {"a singleton at 255", chain_program([{255_u8, 255_u8}]), [255..255]},
    {"an inclusive range from 0", chain_program([{0_u8, 3_u8}]), [0..3]},
    {"an inclusive range to 255", chain_program([{252_u8, 255_u8}]), [252..255]},
    {"a middle range", chain_program([{0x61_u8, 0x63_u8}]), [0x61..0x63]},
    {"every byte", chain_program([{0_u8, 255_u8}]), [0..255]},
    {"sparse singletons at 0 and 255 around a range",
     hand_built_program([sparse_state(0, 3), match_state],
       [HandTransition.new(0_u8, 0_u8, 1), HandTransition.new(10_u8, 20_u8, 1), HandTransition.new(255_u8, 255_u8, 1)]),
     [0..0, 10..20, 255..255]},
    {"sparse ranges from 0 and to 255",
     hand_built_program([sparse_state(0, 2), match_state],
       [HandTransition.new(0_u8, 1_u8, 1), HandTransition.new(254_u8, 255_u8, 1)]),
     [0..1, 254..255]},
    {"byte states and a sparse state together",
     hand_built_program([byte_state(0_u8, 0_u8, 1), sparse_state(0, 1), match_state],
       [HandTransition.new(255_u8, 255_u8, 2)]),
     [0..0, 255..255]},
  ]
end

describe "Mica::Regex short matches" do
  describe "ShortMatch.analyze" do
    it_satisfies "REGEX-R3-short-match", "bounds the match length and finds the final bytes" do
      analysis = short_match("[a-q][^u-z]{13}x").should_not be_nil
      analysis.longest.should eq(1 + 13 * 4 + 1)
      analysis.list_of_final_bytes.should eq(['x'.ord.to_u8])
      both = short_match("ab|cd").should_not be_nil
      both.longest.should eq(2)
      both.list_of_final_bytes.sort.should eq(['b'.ord.to_u8, 'd'.ord.to_u8])
      short_match("(?i)ax").should_not(be_nil).list_of_final_bytes.sort.should eq(['X'.ord.to_u8, 'x'.ord.to_u8])
    end

    it_satisfies "REGEX-R3-short-match", "keeps no final bytes when a match can be empty or end in many bytes" do
      short_match("a?").should_not(be_nil).list_of_final_bytes.should be_empty
      short_match("a[b-z]").should_not(be_nil).list_of_final_bytes.should be_empty
      short_match("\\bé\\b").should_not(be_nil).list_of_final_bytes.should eq([0xA9_u8])
    end

    it_satisfies "REGEX-R3-short-match", "refuses loops and matches longer than its bound" do
      short_match("a+").should be_nil
      short_match("(?:ab)*c").should be_nil
      short_match("a{#{Mica::Regex::ShortMatch::BOUND + 1}}").should be_nil
      short_match("a{#{Mica::Regex::ShortMatch::BOUND}}").should_not be_nil
    end
  end

  describe "ShortMatch lengths" do
    it_satisfies "REGEX-R3-short-match", "analyzes lengths of 0 and BOUND and refuses BOUND + 1" do
      none = Mica::Regex::ShortMatch.analyze(hand_built_program([match_state])).should_not be_nil
      none.longest.should eq(0_u16)
      none.shortest.should eq(0_u16)
      bound = Mica::Regex::ShortMatch::BOUND.to_i32
      at_bound = Mica::Regex::ShortMatch.analyze(chain_program(Array.new(bound) { {0x61_u8, 0x61_u8} })).should_not be_nil
      at_bound.longest.should eq(512_u16)
      at_bound.shortest.should eq(512_u16)
      Mica::Regex::ShortMatch.analyze(chain_program(Array.new(bound + 1) { {0x61_u8, 0x61_u8} })).should be_nil
      short_match("a{0}").should_not(be_nil).longest.should eq(0_u16)
      short_match("a{512}").should_not(be_nil).longest.should eq(512_u16)
      short_match("a{513}").should be_nil
    end

    it_satisfies "REGEX-R3-short-match", "builds from a program with lengths of 0 and BOUND and refuses BOUND + 1" do
      program = chain_program([{0x61_u8, 0x61_u8}])
      [0_u16, 512_u16].each do |length|
        built = Mica::Regex::ShortMatch.new(length, [] of UInt8, length, program)
        built.longest.should eq(length)
        built.shortest.should eq(length)
      end
      expect_raises(ArgumentError, "ShortMatch longest 513 is outside 0..512") do
        Mica::Regex::ShortMatch.new(513_u16, [] of UInt8, 0_u16, program)
      end
      expect_raises(ArgumentError, "ShortMatch shortest 513 is outside 0..512") do
        Mica::Regex::ShortMatch.new(512_u16, [] of UInt8, 513_u16, program)
      end
    end

    it_satisfies "REGEX-R3-short-match", "keeps longest as the shortest length when the match state cannot be reached" do
      Mica::Regex::StartFilter.shortest_match(hand_built_program([fail_state, match_state])).should eq(Int32::MAX)
      nothing = Mica::Regex::ShortMatch.analyze(hand_built_program([fail_state, match_state])).should_not be_nil
      nothing.longest.should eq(0_u16)
      nothing.shortest.should eq(0_u16)
      nothing.skips_short_stretches?.should be_false
      one_byte = hand_built_program([byte_state(0x61_u8, 0x61_u8, 1), fail_state, match_state])
      Mica::Regex::StartFilter.shortest_match(one_byte).should eq(Int32::MAX)
      after_a_byte = Mica::Regex::ShortMatch.analyze(one_byte).should_not be_nil
      after_a_byte.longest.should eq(1_u16)
      after_a_byte.shortest.should eq(1_u16)
      after_a_byte.skips_short_stretches?.should be_false
      program = Mica::Regex::Expression.new("a[^\\s\\S]", compile_limits: Mica::Regex::CompileLimits::TRUSTED_PATTERN).program
      never = Mica::Regex::ShortMatch.analyze(program).should_not be_nil
      never.shortest.should eq(never.longest)
      never.shortest.should be <= Mica::Regex::ShortMatch::BOUND
      never.skips_short_stretches?.should be_false
    end

    it_satisfies "REGEX-R3-short-match", "converts lengths of 0 and BOUND from Int32 and refuses -1 and BOUND + 1" do
      [0, 512].each do |length|
        built = Mica::Regex::ShortMatch.new(length, [] of UInt8, length)
        built.longest.should eq(length.to_u16)
        built.shortest.should eq(length.to_u16)
      end
      expect_raises(ArgumentError, "ShortMatch longest 513 is outside 0..512") do
        Mica::Regex::ShortMatch.new(513, [] of UInt8)
      end
      expect_raises(ArgumentError, "ShortMatch longest -1 is outside 0..512") do
        Mica::Regex::ShortMatch.new(-1, [] of UInt8)
      end
      expect_raises(ArgumentError, "ShortMatch shortest 513 is outside 0..512") do
        Mica::Regex::ShortMatch.new(512, [] of UInt8, 513)
      end
      expect_raises(ArgumentError, "ShortMatch shortest -1 is outside 0..512") do
        Mica::Regex::ShortMatch.new(512, [] of UInt8, -1)
      end
    end
  end

  describe "the outside-byte table" do
    it_satisfies "REGEX-R3-short-match", "sets all 256 entries over a prefilled table for a program that reads no bytes" do
      program = hand_built_program([match_state])
      filled_table(program, false).should eq(Array(Bool).new(256, true))
      filled_table(program, true).should eq(Array(Bool).new(256, true))
      Mica::Regex::ShortMatch.outside_bytes(program).to_a.should eq(Array(Bool).new(256, true))
      analyzed_table(program).should eq(Array(Bool).new(256, true))
    end

    it_satisfies "REGEX-R3-short-match", "clears singletons and inclusive ranges at 0 and 255 and keeps their neighbors" do
      # Each program, the bytes it reads, and the neighbors left outside.
      list_of_cases = [
        {chain_program([{0_u8, 0_u8}]), [0], [1]},
        {chain_program([{255_u8, 255_u8}]), [255], [254]},
        {chain_program([{0_u8, 3_u8}]), [0, 1, 2, 3], [4]},
        {chain_program([{252_u8, 255_u8}]), [252, 253, 254, 255], [251]},
        {chain_program([{0x61_u8, 0x63_u8}]), [0x61, 0x62, 0x63], [0x60, 0x64]},
        {hand_built_program([sparse_state(0, 2), match_state],
          [HandTransition.new(0_u8, 0_u8, 1), HandTransition.new(255_u8, 255_u8, 1)]), [0, 255], [1, 254]},
        {hand_built_program([sparse_state(0, 1), match_state], [HandTransition.new(10_u8, 20_u8, 1)]),
         (10..20).to_a, [9, 21]},
      ]
      list_of_cases.each do |(program, list_of_cleared, list_of_neighbors)|
        [false, true].each do |prefill|
          table = filled_table(program, prefill)
          list_of_cleared.each { |byte| table[byte].should be_false }
          list_of_neighbors.each { |byte| table[byte].should be_true }
        end
      end
    end

    it_satisfies "REGEX-R3-short-match", "matches an independently worked-out table at all 256 bytes through outside_bytes and analyze" do
      list_of_table_fixtures.each do |(name, program, list_of_read_ranges)|
        expected = expected_outside(list_of_read_ranges)
        {name, filled_table(program, false)}.should eq({name, expected})
        {name, filled_table(program, true)}.should eq({name, expected})
        {name, Mica::Regex::ShortMatch.outside_bytes(program).to_a}.should eq({name, expected})
        {name, analyzed_table(program)}.should eq({name, expected})
      end
    end

    it_satisfies "REGEX-R3-short-match", "skips short stretches only from SKIP_SHORTEST bytes and only with an outside byte" do
      Mica::Regex::ShortMatch::SKIP_SHORTEST.should eq(4)
      below = Mica::Regex::ShortMatch.analyze(chain_program(Array.new(3) { {0x61_u8, 0x61_u8} })).should_not be_nil
      below.shortest.should eq(3_u16)
      below.skips_short_stretches?.should be_false
      at = Mica::Regex::ShortMatch.analyze(chain_program(Array.new(4) { {0x61_u8, 0x61_u8} })).should_not be_nil
      at.shortest.should eq(4_u16)
      at.skips_short_stretches?.should be_true
      every_byte = Mica::Regex::ShortMatch.analyze(chain_program(Array.new(4) { {0_u8, 255_u8} })).should_not be_nil
      every_byte.shortest.should eq(4_u16)
      (0..255).none? { |byte| every_byte.outside?(byte.to_u8) }.should be_true
      every_byte.skips_short_stretches?.should be_false

      one_outside = StaticArray(Bool, 256).new(false)
      one_outside[255] = true
      Mica::Regex::ShortMatch.new(4, [] of UInt8, 3, one_outside).skips_short_stretches?.should be_false
      Mica::Regex::ShortMatch.new(4, [] of UInt8, 4, one_outside).skips_short_stretches?.should be_true
      Mica::Regex::ShortMatch.new(4, [] of UInt8, 4, StaticArray(Bool, 256).new(false)).skips_short_stretches?.should be_false
    end
  end

  describe "searching from each start" do
    it_satisfies "REGEX-R3-short-match", "takes over from a thrashing forward cache and finds what the two-phase search finds" do
      expression = Mica::Regex::Expression.new("[a-q][^u-z]{13}x", compile_limits: Mica::Regex::CompileLimits::TRUSTED_PATTERN)
      program = expression.program
      haystack = english_like(60_000)
      pool = Mica::Regex::CachePool.new(max_bytes: 64_i64 * 1024 * 1024, max_cache_bytes: 96_i64 * 1024)
      expected = spans_by_call(program, haystack, Mica::Regex::Engine::TwoPhase, pool)
      expected.size.should be > 10
      spans_by_call(program, haystack, Mica::Regex::Engine::Auto, pool).should eq(expected)
      spans_by_call(program, haystack, Mica::Regex::Engine::EachStart, pool).should eq(expected)
      lease = program.plan.lease(pool)
      forward = program.plan.forward.should_not be_nil
      lease.forward_cache(forward).should_not(be_nil).thrashing?.should be_true
      program.plan.give_back(lease)
    end

    it_satisfies "REGEX-R3-short-match", "decides Unicode word assertions and finds starts next to non-ASCII text" do
      haystack = "été à l'école, naïve façade; über ÉCOLE été"
      ["\\b\\w{2,5}\\b", "\\B\\w{1,2}\\b", "(?i)\\bé\\w{0,3}", "\\p{L}{3,4}\\b", "(?aW:\\b)\\w{2}"].each do |source|
        program = Mica::Regex::Expression.new(source, compile_limits: Mica::Regex::CompileLimits::TRUSTED_PATTERN).program
        pool = Mica::Regex::CachePool.new
        expected = spans_by_call(program, haystack, Mica::Regex::Engine::PikeVM, pool)
        spans_by_call(program, haystack, Mica::Regex::Engine::EachStart, pool).should eq(expected)
        spans_by_call(program, haystack, Mica::Regex::Engine::Auto, pool).should eq(expected)
      end
    end

    it_satisfies "REGEX-R3-short-match", "skips the starts too close before a byte no match holds, finding what the two-phase search finds" do
      analysis = short_match("[a-q][^u-z]{20}[x\\xE0-\\xFF]").should_not be_nil
      analysis.shortest.should eq(22)
      analysis.skips_short_stretches?.should be_true
      analysis.outside?('u'.ord.to_u8).should be_true
      analysis.outside?('x'.ord.to_u8).should be_false
      analysis.outside?('a'.ord.to_u8).should be_false
      short_match("a?b{0,3}").should_not(be_nil).skips_short_stretches?.should be_false
      ["[a-q][^u-z]{20}[x\\xE0-\\xFF]", "[a-q][^u-z]{5}x", "\\b[a-h]{2,9}\\b", "(?i)[a-e][^vy]{3,12}"].each do |source|
        program = Mica::Regex::Expression.new(source, compile_limits: Mica::Regex::CompileLimits::TRUSTED_PATTERN).program
        pool = Mica::Regex::CachePool.new
        haystack = english_like(20_000) + "abcdefghijklmnopqrstàáx"
        expected = spans_by_call(program, haystack, Mica::Regex::Engine::TwoPhase, pool)
        spans_by_call(program, haystack, Mica::Regex::Engine::EachStart, pool).should eq(expected)
      end
    end

    it_satisfies "REGEX-R3-complexity", "reads each byte about once from each start when bytes no match holds cut every stretch short" do
      program = SearchComplexity.program("[a-q][^u-z]{80}[x\\xE0-\\xFF]")
      measurements = SearchComplexity::SIZES.map do |scale|
        haystack = "abcdefghu" * (500 * scale)
        searcher = Mica::Regex::Searcher.new(program, haystack, SearchComplexity::WIDE, nil, Mica::Regex::Engine::EachStart)
        searcher.find(0, Mica::Regex::MatchOptions::None, false).should be_nil
        searcher.finish
        # Validation reads each byte once, the outside-byte scan once more.
        searcher.meter.operations.should be <= 2_i64 * haystack.bytesize + 64
        SearchComplexity::Measurement.new(scale, searcher.meter.operations, 2_i64 * (haystack.bytesize + 1))
      end
      SearchComplexity.check("from each start past outside bytes", measurements, 1.1, false).should eq([] of String)
    end

    it_satisfies "REGEX-R3-complexity", "from each start stays linear in n with work <= 2·m·(n + 1) when every start reads its longest" do
      # Every start reads 14 bytes and dies on the 15th, no match ever
      # completes, and the final bytes (u-z) are too many to skip by.
      program = SearchComplexity.program("[a-q][^u-z]{13}[u-z]")
      program.plan.short_match.should_not(be_nil).list_of_final_bytes.should be_empty
      measurements = SearchComplexity::SIZES.map do |scale|
        haystack = "a" * (4_000 * scale)
        searcher = Mica::Regex::Searcher.new(program, haystack, SearchComplexity::WIDE, nil, Mica::Regex::Engine::EachStart)
        searcher.find(0, Mica::Regex::MatchOptions::None, false).should be_nil
        searcher.finish
        SearchComplexity::Measurement.new(scale, searcher.meter.operations, program.state_count.to_i64 * (haystack.bytesize + 1))
      end
      SearchComplexity.check("from each start [a-q][^u-z]{13}[u-z]", measurements, 2.0, false).should eq([] of String)
    end
  end
end
