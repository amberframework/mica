require "./support"

# One entry of a mapping: how it is written, whether the mapping writes the key
# itself, and the pairs that it brings.
private record Entry, text : String, own : Bool, list_of_pairs : Array({Int64, String})

private ENTRIES = [
  Entry.new("1: own", true, [{1_i64, "own"}]),
  Entry.new("0x1: hex", true, [{1_i64, "hex"}]),
  Entry.new("2: two", true, [{2_i64, "two"}]),
  Entry.new("<<: *a", false, [{1_i64, "a1"}]),
  Entry.new("<<: [*b, *a]", false, [{2_i64, "b2"}, {1_i64, "a1"}]),
]

# The first entry of *entries* that writes a key again, by the rule alone: the
# mapping names each key once, and `<<` once.
private def first_duplicate(entries : Array(Entry)) : Int32?
  entries.each_index.find do |index|
    entry = entries[index]
    entries[0, index].any? do |earlier|
      earlier.own == entry.own && (!entry.own || earlier.list_of_pairs[0][0] == entry.list_of_pairs[0][0])
    end
  end
end

private def expected_values(entries : Array(Entry)) : Hash(Int64, String)
  merged, own = entries.partition { |entry| !entry.own }
  merged.flat_map(&.list_of_pairs).to_h.merge(own.flat_map(&.list_of_pairs).to_h)
end

private def document(entries : Array(Entry)) : String
  "- &a {1: a1}\n- &b {2: b2}\n- {#{entries.map(&.text).join(", ")}}\n"
end

private def line_of_duplicate(source : String, **options) : Int32
  error = yaml_error { yaml_parse(source, **options) }
  error.should be_a Mica::YAML::SyntaxError
  error.message.to_s.should contain "found duplicate key"
  error.as(Mica::ParseError).line_number.to_i32
end

describe Mica::YAML::DuplicateKeys do
  it_satisfies "YAML-3.2.1.1-unique-keys", "rejects a key that a mapping writes twice" do
    line_of_duplicate("a: 1\nb: 2\na: 3\n").should eq 3
    line_of_duplicate("? a\n: 1\n'a': 2\n").should eq 3
    line_of_duplicate("x:\n  - k: 1\n    k: 2\n").should eq 3
    line_of_duplicate("? [a, b]\n: 1\n? [a, b]\n: 2\n").should eq 3
    line_of_duplicate("? {a: 1, b: 2}\n: 1\n? {b: 2, a: 1}\n: 2\n").should eq 3
    line_of_duplicate("~: 1\n: 2\n").should eq 2
    expect_raises(Mica::YAML::SyntaxError, "found duplicate key") do
      Mica::YAML.parse_all("a: 1\n---\na: 1\na: 2\n", limits: YAML_LIMITS, timeout: nil)
    end
  end

  it_satisfies "YAML-3.2.1.1-unique-keys", "compares keys by the value the schema gives them" do
    line_of_duplicate("1: a\n0x1: b\n").should eq 2
    line_of_duplicate("1: a\n1.0: b\n").should eq 2
    yaml_parse("1: a\n'1': b\n").as_h.size.should eq 2
    yaml_parse("1: a\n0x1: b\n", schema: Mica::YAML::Schema::JSON).as_h.size.should eq 2
    yaml_parse("a: 1\nA: 2\n").as_h.size.should eq 2
  end

  it "keeps mappings apart" do
    yaml_parse("a: {k: 1}\nb: {k: 1}\nk: 1\n").as_h.size.should eq 3
    Mica::YAML.parse_all("a: 1\n---\na: 1\n", limits: YAML_LIMITS, timeout: nil).size.should eq 2
  end

  it "keeps the last value in the libyaml dialect and when asked" do
    last_wins, reject = Mica::YAML::DuplicateKeys::LastWins, Mica::YAML::DuplicateKeys::Reject
    libyaml = Mica::YAML::Dialect::LibYAML
    yaml_parse("a: 1\na: 2\n", duplicate_keys: last_wins)["a"].as_i.should eq 2
    yaml_parse("a: 1\na: 2\n", dialect: libyaml)["a"].as_i.should eq 2
    Mica::YAML.parse_all("a: 1\na: 2\n", limits: YAML_LIMITS, timeout: nil, dialect: libyaml)[0]["a"].as_i.should eq 2
    line_of_duplicate("a: 1\na: 2\n", dialect: libyaml, duplicate_keys: reject).should eq 2
  end

  it "counts << as an ordinary key when nothing is merged" do
    line_of_duplicate("<<: 1\n<<: 2\n").should eq 2
    line_of_duplicate("- &a {x: 1}\n- <<: *a\n  <<: *a\n", merge_keys: false).should eq 3
  end

  # Rule: a mapping names each key once; what `<<` brings gives way to the
  # mapping's own key, whichever comes first.
  it_satisfies "YAML-MERGE-KEYS", "agrees with the rule for every mapping of up to four entries" do
    mappings = 0_u16
    (0..4).each do |size|
      Indexable.each_cartesian(Array.new(size, ENTRIES)) do |entries|
        source = document(entries)
        mappings += 1_u16
        if first_duplicate(entries)
          line_of_duplicate(source).should eq(3), source
        else
          yaml_parse(source)[2].as_h.to_h { |key, value| {key.as_i, value.as_s} }.should eq(expected_values(entries)), source
        end
      end
    end
    mappings.should eq 781_u16
  end
end
