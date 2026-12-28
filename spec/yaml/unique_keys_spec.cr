require "./support"

private LAST_WINS = Mica::YAML::DuplicateKeys::LastWins
private REJECT    = Mica::YAML::DuplicateKeys::Reject
private LIBYAML   = Mica::YAML::Dialect::LibYAML

# One entry of a mapping: how it is written, the names it takes, which the
# mapping may take once each, and the pairs that it brings. An entry that takes
# only the merge sign brings pairs that give way to the mapping's own.
private struct Entry
  getter text : String
  getter names : Array(String)
  getter pairs : Hash(Mica::YAML::Any, Mica::YAML::Any)

  def initialize(@text : String, @names : Array(String), pairs : String)
    @pairs = yaml_parse(pairs).as_h
  end

  def merges? : Bool
    names == ["merge sign"]
  end
end

private ENTRIES = [
  Entry.new("1: own", ["1"], "{1: own}"),
  Entry.new("0x1: hex", ["1"], "{1: hex}"),
  Entry.new("2: two", ["2"], "{2: two}"),
  Entry.new("'<<': quoted", ["<<"], "{'<<': quoted}"),
  Entry.new("<<: *a", ["merge sign"], "{1: a1}"),
  Entry.new("<<: [*b, *a]", ["merge sign"], "{2: b2, 1: a1}"),
  Entry.new("<<: *c", ["merge sign"], "{'<<': c3}"),
  Entry.new("<<: []", ["merge sign"], "{}"),
  Entry.new("<<: plain", ["merge sign", "<<"], "{'<<': plain}"),
  Entry.new("<<: [*a, 1]", ["merge sign", "<<"], "{'<<': [{1: a1}, 1]}"),
]

# The first entry of *entries* that takes a name again.
private def first_duplicate(entries : Array(Entry)) : UInt8?
  list_of_taken = [] of String
  entries.each_with_index do |entry, index|
    return index.to_u8 if entry.names.any? { |name| list_of_taken.includes?(name) }
    list_of_taken.concat(entry.names)
  end
end

# The last own value of a key counts; without one, the first merged value.
private def expected_values(entries : Array(Entry)) : Hash(Mica::YAML::Any, Mica::YAML::Any)
  merging, own = entries.partition(&.merges?)
  (merging.reverse + own).reduce({} of Mica::YAML::Any => Mica::YAML::Any) { |values, entry| values.merge(entry.pairs) }
end

# The first entry is on line 5, and each key starts in column 3.
private def document(entries : Array(Entry)) : String
  String.build do |io|
    io << "- &a {1: a1}\n- &b {2: b2}\n- &c {'<<': c3}\n- {\n"
    entries.each { |entry| io << "  " << entry.text << ",\n" }
    io << "  }\n"
  end
end

# The line and the column of the "found duplicate key" error that the block raises.
private def place_of_duplicate(& : ->) : {UInt32, UInt32}
  error = yaml_error { yield }
  fail "expected a SyntaxError, got #{error.inspect}" unless error.is_a?(Mica::YAML::SyntaxError)
  error.message.to_s.should start_with "found duplicate key (line #{error.line_number}, column #{error.column_number}, "
  {error.line_number.to_u32, error.column_number.to_u32}
end

private def place_of_duplicate(source : String, **options) : {UInt32, UInt32}
  place_of_duplicate { yaml_parse(source, **options) }
end

# Resolves *source* with at most three merged entries. The composer counts
# aliases against the same limit and stops first in `parse`, so the graph is
# composed with the usual limits here.
private def merge_with_limit(source : String) : Mica::YAML::Any
  parser = Mica::YAML::PullParser.new(source, limits: YAML_LIMITS, timeout: nil)
  root = Mica::YAML::Composer.new(parser, YAML_LIMITS).next_document || fail "expected a document"
  limits = Mica::YAML::ParseLimits.custom(max_alias_expansion: 3_i64)
  Mica::YAML::Resolver.new(Mica::YAML::Schema::Core, true, REJECT, limits, parser.meter).resolve(root)
end

private def parse_every(source : String, **options) : Array(Mica::YAML::Any)
  Mica::YAML.parse_all(source, **options, limits: YAML_LIMITS, timeout: nil)
end

describe Mica::YAML::DuplicateKeys do
  describe ".default_for" do
    yaml12 = Mica::YAML::Dialect::YAML12

    it "is Reject for the YAML 1.2 dialect and LastWins for the libyaml dialect" do
      Mica::YAML::DuplicateKeys.default_for(yaml12).should eq REJECT
      Mica::YAML::DuplicateKeys.default_for(LIBYAML).should eq LAST_WINS
    end

    context "at the boundary: a key once" do
      it "gives a value that accepts it in both dialects" do
        yaml_parse("a: 1\n", duplicate_keys: Mica::YAML::DuplicateKeys.default_for(yaml12))["a"].as_i64.should eq 1_i64
        yaml_parse("a: 1\n", duplicate_keys: Mica::YAML::DuplicateKeys.default_for(LIBYAML))["a"].as_i64.should eq 1_i64
      end
    end

    context "just past the boundary: a key twice" do
      it "gives a value that rejects it only for the YAML 1.2 dialect" do
        yaml_parse("a: 1\na: 2\n", duplicate_keys: Mica::YAML::DuplicateKeys.default_for(LIBYAML))["a"].as_i64.should eq 2_i64
        expect_raises(Mica::YAML::SyntaxError, "found duplicate key (line 2, column 1, byte 5)") do
          yaml_parse("a: 1\na: 2\n", duplicate_keys: Mica::YAML::DuplicateKeys.default_for(yaml12))
        end
      end
    end
  end
end

describe Mica::YAML do
  describe ".parse" do
    it "keeps mappings apart" do
      yaml_parse("a: {k: 1}\nb: {k: 1}\nk: 1\n").as_h.size.should eq 3
    end

    it_satisfies "YAML-3.2.1.1-unique-keys", "compares keys by the value the schema gives them" do
      place_of_duplicate("1: a\n0x1: b\n").should eq({2, 1})
      place_of_duplicate("1: a\n1.0: b\n").should eq({2, 1})
      yaml_parse("1: a\n'1': b\n").as_h.size.should eq 2
      yaml_parse("1: a\n0x1: b\n", schema: Mica::YAML::Schema::JSON).as_h.size.should eq 2
      yaml_parse("a: 1\nA: 2\n").as_h.size.should eq 2
    end

    it "accepts .nan twice, because it equals no key" do
      yaml_parse(".nan: 1\n.nan: 2\n").as_h.values.map(&.as_i64).should eq [1_i64, 2_i64]
    end

    it "names the anchor's place when the repeated key is an alias" do
      place_of_duplicate("b: 1\n? &k a\n: 2\n? *k\n: 3\n").should eq({2, 3})
    end

    it "keeps the last value in the libyaml dialect and when asked" do
      yaml_parse("a: 1\na: 2\n", duplicate_keys: LAST_WINS)["a"].as_i64.should eq 2_i64
      yaml_parse("a: 1\na: 2\n", dialect: LIBYAML)["a"].as_i64.should eq 2_i64
      place_of_duplicate("a: 1\na: 2\n", dialect: LIBYAML, duplicate_keys: REJECT).should eq({2, 1})
    end

    it "merges both of two << in the libyaml dialect and when asked, and the first one wins" do
      source = "- &a {x: 1, y: 1}\n- &b {x: 2, z: 2}\n- <<: *a\n  <<: *b\n"
      expected = {"x" => 1_i64, "y" => 1_i64, "z" => 2_i64}
      yaml_parse(source, duplicate_keys: LAST_WINS)[2].as_h.to_h { |key, value| {key.as_s, value.as_i64} }.should eq expected
      yaml_parse(source, dialect: LIBYAML)[2].as_h.to_h { |key, value| {key.as_s, value.as_i64} }.should eq expected
    end

    it_satisfies "YAML-MERGE-KEYS", "takes a key from the first mapping of a merged sequence that has it" do
      merged = yaml_parse("<<: [{x: 1, y: 1}, {x: 2, z: 2}]\n").as_h
      merged.to_h { |key, value| {key.as_s, value.as_i64} }.should eq({"x" => 1_i64, "y" => 1_i64, "z" => 2_i64})
    end

    # Rule: a mapping names each key once, and writes `<<` once, whatever its
    # value is; what `<<` brings gives way to the mapping's own key, whichever
    # comes first. Where repeated keys are allowed, the last own value and the
    # first merged value count.
    it_satisfies "YAML-MERGE-KEYS", "agrees with the rule for every mapping of up to four entries" do
      mappings = 0_u16
      (0..4).each do |size|
        Indexable.each_cartesian(Array.new(size, ENTRIES)) do |entries|
          source = document(entries)
          expected = expected_values(entries)
          mappings += 1_u16
          if index = first_duplicate(entries)
            place_of_duplicate(source).should eq({5_u8 + index, 3}), source
          else
            yaml_parse(source)[3].as_h.should eq(expected), source
          end
          yaml_parse(source, duplicate_keys: LAST_WINS)[3].as_h.should eq(expected), source
          yaml_parse(source, dialect: LIBYAML)[3].as_h.should eq(expected), source
        end
      end
      mappings.should eq 11_111_u16
    end

    context "at the boundary: each key once" do
      it "accepts the empty mapping, and one key" do
        yaml_parse("{}\n").as_h.size.should eq 0
        yaml_parse("a: 1\n")["a"].as_i64.should eq 1_i64
      end

      it "accepts a merged key that the mapping writes once itself, before or after the <<" do
        yaml_parse("- &a {x: 1}\n- <<: *a\n  x: 2\n")[1]["x"].as_i64.should eq 2_i64
        yaml_parse("- &a {x: 1}\n- x: 2\n  <<: *a\n")[1]["x"].as_i64.should eq 2_i64
      end

      it "accepts one << beside a quoted or !!str '<<'" do
        yaml_parse("- &a {x: 1}\n- <<: *a\n  '<<': 2\n")[1]["<<"].as_i64.should eq 2_i64
        yaml_parse("- &a {x: 1}\n- <<: *a\n  !!str <<: 2\n")[1]["<<"].as_i64.should eq 2_i64
      end
    end

    context "just past the boundary: a key twice" do
      it_satisfies "YAML-3.2.1.1-unique-keys", "rejects a key that a mapping writes twice" do
        expect_raises(Mica::YAML::SyntaxError, "found duplicate key (line 3, column 1, byte 10)") { yaml_parse("a: 1\nb: 2\na: 3\n") }
        place_of_duplicate("{a: 1, a: 2}\n").should eq({1, 8})
        place_of_duplicate("? a\n: 1\n'a': 2\n").should eq({3, 1})
        place_of_duplicate("x:\n  - k: 1\n    k: 2\n").should eq({3, 5})
        place_of_duplicate("? [a, b]\n: 1\n? [a, b]\n: 2\n").should eq({3, 3})
        place_of_duplicate("? {a: 1, b: 2}\n: 1\n? {b: 2, a: 1}\n: 2\n").should eq({3, 3})
        place_of_duplicate("~: 1\n: 2\n").should eq({2, 1})
      end

      it "rejects a second own value of a merged key" do
        place_of_duplicate("- &a {x: 1}\n- <<: *a\n  x: 2\n  x: 3\n").should eq({4, 3})
      end

      it "rejects a second <<, whether or not either value merges" do
        ["*a", "[]", "[*a]", "1", "[*a, 1]"].each_repeated_permutation(2) do |values|
          place_of_duplicate("- &a {x: 1}\n- <<: #{values[0]}\n  <<: #{values[1]}\n").should eq({3, 3}), values.to_s
        end
      end

      it "rejects a second << written with the merge tag or through an alias" do
        place_of_duplicate("- &a {x: 1}\n- <<: *a\n  !!merge '<<': *a\n").should eq({3, 3})
        place_of_duplicate("- &a {x: 1}\n- ? &m <<\n  : *a\n  ? *m\n  : *a\n").should eq({2, 5})
      end

      it "rejects a second << when << is an ordinary key" do
        place_of_duplicate("- &a {x: 1}\n- <<: *a\n  <<: *a\n", merge_keys: false).should eq({3, 3})
      end
    end
  end

  describe ".parse_all" do
    it "keeps the last value in the libyaml dialect and when asked" do
      parse_every("a: 1\na: 2\n", dialect: LIBYAML)[0]["a"].as_i64.should eq 2_i64
      parse_every("a: 1\na: 2\n", duplicate_keys: LAST_WINS)[0]["a"].as_i64.should eq 2_i64
    end

    context "at the boundary: a key once in each document" do
      it "accepts it" do
        parse_every("a: 1\n---\na: 2\n").map(&.["a"].as_i64).should eq [1_i64, 2_i64]
      end
    end

    context "just past the boundary: a key twice in the second document" do
      it_satisfies "YAML-3.2.1.1-unique-keys", "rejects it" do
        expect_raises(Mica::YAML::SyntaxError, "found duplicate key (line 4, column 1, byte 14)") do
          parse_every("a: 1\n---\na: 1\na: 2\n")
        end
      end
    end
  end
end

describe Mica::YAML::Resolver do
  describe "#resolve" do
    it "returns the value of a composed document with its merged entries" do
      merge_with_limit("<<: {a: 1}\nb: 2\n").as_h.to_h { |key, value| {key.as_s, value.as_i64} }.should eq({"a" => 1_i64, "b" => 2_i64})
    end

    context "at the boundary: as many merged entries as max_alias_expansion allows" do
      it_satisfies "YAML-LIMIT-ALIAS-EXPANSION", "merges them, counted over the whole document" do
        merge_with_limit("- <<: {a: 1}\n- <<: [{b: 2}, {c: 3}]\n")[1].as_h.size.should eq 2
      end
    end

    context "just past the boundary: one merged entry more" do
      it_satisfies "YAML-LIMIT-ALIAS-EXPANSION", "stops at the << that brings it" do
        message = "Merge keys copy more than max_alias_expansion (3) entries (line 3, column 3, byte 22)"
        ["<<: [{b: 2}, {c: 3, d: 4}]", "<<: {b: 2, c: 3, d: 4}"].each do |source|
          error = expect_raises(Mica::YAML::ParseLimitError, message) { merge_with_limit("- <<: {a: 1}\n- x: 0\n  #{source}\n") }
          error.limit.should eq "max_alias_expansion"
        end
      end
    end
  end
end
