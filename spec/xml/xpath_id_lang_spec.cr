require "../spec_helper"

private IDS = <<-XML
  <!DOCTYPE r [<!ATTLIST e k ID #IMPLIED n CDATA #IMPLIED><!ATTLIST f k CDATA #IMPLIED>]>
  <r><e k="a" n="c">1</e><e k="b">2<e k="d">3</e></e><f k="c"/><ref>b  x</ref><ref>a</ref></r>
  XML

private def ids(document : Mica::XML::Document, path : String) : Array(String?)
  document.xpath_nodes(path).map(&.["k"]?).to_a
end

private LANGUAGES = %(<r xml:lang="en-US"><p n="1">t</p><q xml:lang="fr"/><s xml:lang=""><p n="2"/></s></r>)

# One element of the id() walk: its name and its attribute k. Only the k of an
# element e is declared with type ID.
private record Entry, name : Char, key : String?

private ENTRIES = [Entry.new('e', nil), Entry.new('e', "a"), Entry.new('e', "b"), Entry.new('f', "a")]

# Returns the document of *entries*, numbered from 0 in attribute n. Bit i of
# *nesting* puts entry i + 1 inside entry i; without it, entry i closes first.
private def document_of(entries : Array(Entry), nesting : UInt8) : String
  String.build do |io|
    io << "<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r>"
    open = [] of Char
    entries.each_with_index do |entry, index|
      io << "</" << open.pop << '>' if index > 0 && nesting.bit(index - 1) == 0
      io << '<' << entry.name << " n='" << index << '\''
      entry.key.try { |key| io << " k='" << key << '\'' }
      io << '>'
      open << entry.name
    end
    open.reverse_each { |name| io << "</" << name << '>' }
    io << "</r>"
  end
end

# Returns a document of nested elements, one per language in *path*; nil is an
# element without `xml:lang`.
private def nested(path : Array(String?)) : String
  String.build do |io|
    path.each { |language| io << (language ? %(<e xml:lang="#{language}">) : "<e>") }
    path.size.times { io << "</e>" }
  end
end

# The rule of lang(): the innermost element with xml:lang decides, and it
# matches a language that is equal to it or that continues with a hyphen.
private def language_matches?(path : Array(String?), wanted : String) : Bool
  return false unless nearest = path.compact.last?.try(&.downcase)
  nearest == wanted.downcase || nearest.starts_with?("#{wanted.downcase}-")
end

private def limit(operations : UInt16) : Mica::Core::WorkBudget
  Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
end

# 100 nested elements; the outermost has the ID and the language.
private DEEP = %(<!DOCTYPE e [<!ATTLIST e k ID #IMPLIED>]><e k="a" xml:lang="en">#{"<e>" * 98}<f/>#{"</e>" * 99})

# No attribute has the type ID.
private CDATA_ONLY = %(<!DOCTYPE r [<!ATTLIST e k CDATA #IMPLIED>]><r><e k="a"/></r>)

# The attributes of r have no declaration.
private UNDECLARED = %(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r n="1" m="2"><e k="a"/></r>)

# The language is shorter than the wanted one.
private SHORT_LANGUAGE = %(<r xml:lang="e"><e/></r>)

# The language is longer than the wanted one.
private LONG_LANGUAGE = %(<r><e xml:lang="en-US"/></r>)

# Only the second element has a language.
private SIBLING_LANGUAGE = %(<r><e/><f xml:lang="en"/></r>)

# The document, the expression, its exact cost in operations and the number of
# nodes it selects. The steps use `*`: finding a name costs more in a process
# whose hash seed makes names collide.
private COSTS = [
  {DEEP, "id('a')", 122_u16, 1_u8},
  {DEEP, "id('')", 116_u16, 0_u8},
  # The second call reads no attribute again.
  {DEEP, "id('a') | id('a')", 205_u16, 1_u8},
  {DEEP, "/*[lang('en')]", 109_u16, 1_u8},
  {DEEP, "//*[not(*)][lang('en')]", 911_u16, 1_u8},
  # Without an attribute of type ID, the document is not read.
  {CDATA_ONLY, "id('a')", 10_u16, 0_u8},
  # The attributes of r, which has no declared attribute, are not read.
  {UNDECLARED, "id('a')", 24_u16, 1_u8},
  # Without an attribute named lang, the ancestors are not read.
  {"<r><e/></r>", "/*/*[lang('en')]", 102_u16, 0_u8},
  # A declared language that is shorter than the wanted one is not compared.
  {SHORT_LANGUAGE, "/*/*[lang('en')]", 106_u16, 0_u8},
  # The comparison costs the length of the wanted language.
  {LONG_LANGUAGE, "/*/*[lang('en')]", 107_u16, 1_u8},
  # Without a language around the node, the search ends at the document node.
  {SIBLING_LANGUAGE, "/*/*[1][lang('en')]", 111_u16, 0_u8},
]

# XPath 1.0 separates the names with the white space of XML 1.0 production S:
# space, tab, carriage return and line feed.
private SEPARATORS = [" ", "\t", "\r", "\n", "\t\r\n "]

describe "Mica::XML::XPath id() and lang()" do
  describe "id()" do
    it_satisfies "XPATH10-4.1-id", "selects the elements whose ID is in the list" do
      document = Mica::XML.parse(IDS)
      ids(document, "id('a')").should eq ["a"]
      ids(document, "id('d a')").should eq ["a", "d"]
      ids(document, "id('  b\t\n a b ')").should eq ["a", "b"]
      ids(document, "id('\ta\r\nb\nd\t')").should eq ["a", "b", "d"]
    end

    it_satisfies "XPATH10-4.1-id", "takes a no-break space, a form feed and a vertical tab as part of the name" do
      document = Mica::XML.parse(IDS)
      ["\u00a0", "\f", "\v"].each do |character|
        ids(document, "id('a#{character}b')").should be_empty
        ids(document, "id('a#{character}b d')").should eq ["d"]
      end
    end

    it_satisfies "XPATH10-4.1-id", "reads the names from each node of a node set" do
      document = Mica::XML.parse(IDS)
      ids(document, "id(//ref)").should eq ["a", "b"]
      ids(document, "id(//ref[2])").should eq ["a"]
      ids(document, "id(//ref/text())").should eq ["a", "b"]
      ids(document, "id(/r/e/@k)").should eq ["a", "b"]
      ids(document, "id(id('a b')/@k)").should eq ["a", "b"]
    end

    it_satisfies "XPATH10-4.1-id", "converts a number and a boolean to a string" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r><e k="12"/><e k="true"/></r>))
      ids(document, "id(12)").should eq ["12"]
      ids(document, "id(1 = 1)").should eq ["true"]
    end

    it "reads its argument at the node, with its position and the number of nodes" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r><e k="2"/><e k="3"/><w/><w n="2"/><w n="x"/></r>))
      document.xpath("count(/r/w[id(position())])").should eq 2.0
      document.xpath("count(/r/w[id(last())])").should eq 3.0
      document.xpath("count(/r/w[id(@n)])").should eq 1.0
    end

    it_satisfies "XPATH10-4.1-id", "is a node set in paths, predicates and unions" do
      document = Mica::XML.parse(IDS)
      ids(document, "id('b')/e").should eq ["d"]
      ids(document, "id('a b d')[2]").should eq ["b"]
      ids(document, "id('d') | id('a')").should eq ["a", "d"]
      ids(document, "//f/@k[id('d')]/..").should eq ["c"]
      document.xpath("count(//e[id('zz')])").should eq 0.0
      document.xpath("count(//e[id('a')])").should eq 3.0
      document.xpath("string(id('d'))").should eq "3"
    end

    it "is an attribute's ID, and never a namespace declaration's" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e xmlns:a ID #IMPLIED>]><r><e k="b" xmlns:a="b"/></r>))
      ids(document, "id('b')").should be_empty
    end

    it "reads a prefixed name, with and without namespace processing" do
      source = %(<!DOCTYPE p:r [<!ATTLIST p:e p:k ID #IMPLIED>]><p:r xmlns:p="urn:p"><p:e k="a"/><p:e p:k="a" n="2"/></p:r>)
      [true, false].each do |namespace_aware|
        document = Mica::XML.parse(source, Mica::XML::ParserOptions.new(namespace_aware: namespace_aware))
        document.xpath_nodes("id('a')").map(&.["n"]?).to_a.should eq ["2"]
      end
    end

    it "keeps the first declaration of an attribute" do
      id_first = %(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED><!ATTLIST e k CDATA #IMPLIED>]><r><e k="a"/></r>)
      cdata_first = %(<!DOCTYPE r [<!ATTLIST e k CDATA #IMPLIED><!ATTLIST e k ID #IMPLIED>]><r><e k="a"/></r>)
      Mica::XML.parse(id_first).xpath_nodes("id('a')").size.should eq 1
      Mica::XML.parse(cdata_first).xpath_nodes("id('a')").should be_empty
    end

    it "gives an element with two ID attributes once" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED m ID #IMPLIED>]><r><e k="a" m="b"/></r>))
      ["id('a')", "id('b')", "id('b a')"].each { |path| ids(document, path).should eq(["a"]), path }
    end

    # An evaluation reads the IDs once; the next one reads the document again.
    it "sees every kind of edit between two evaluations of one expression" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r><e n="1" k="a"/><e n="2" k="b"/><f n="3" k="a"/></r>))
      first, second, third = document.xpath_nodes("/r/*").to_a
      expression = Mica::XML::XPath.compile("id('a')")
      found = -> { expression.evaluate(document.node).as(Mica::XML::NodeSet).map(&.["n"]).to_a }
      found.call.should eq ["1"]
      second["k"] = "a"
      found.call.should eq ["1"]
      first["k"] = "z"
      found.call.should eq ["2"]
      first["k"] = "a"
      first.delete("k")
      found.call.should eq ["2"]
      third.name = "e"
      second.name = "f"
      found.call.should eq ["3"]
      third.unlink
      found.call.should be_empty
      first["k"] = "a"
      found.call.should eq ["1"]
    end

    # Rule: each name in the list selects the first element e in document order
    # that has it, and the result is in document order without repeats. Each
    # separator stands before, between and after the names.
    it_satisfies "XPATH10-4.1-id", "agrees with the rule for every document of up to four elements" do
      cases = 0_u16
      (0_u8..4_u8).each do |size|
        Indexable.each_cartesian(Array.new(size, ENTRIES)) do |entries|
          (0_u8...(1_u8 << {size, 1_u8}.max - 1)).each do |nesting|
            source = document_of(entries, nesting)
            document = Mica::XML.parse(source)
            [[] of String, ["a"], ["b", "a"], ["a", "a"], ["c"]].each do |names|
              expected = names.compact_map { |name| entries.index(Entry.new('e', name)) }.uniq!.sort!.map(&.to_s)
              SEPARATORS.each do |separator|
                cases += 1_u16
                list = separator + names.join(separator) + separator
                document.xpath_nodes("id('#{list}')").map(&.["n"]).to_a.should eq(expected), "#{list.inspect} in #{source}"
              end
            end
          end
        end
      end
      cases.should eq 58_525_u16
    end

    context "at the boundary: an empty list, no node, and no attribute of type ID" do
      it_satisfies "XPATH10-4.1-id", "selects nothing" do
        document = Mica::XML.parse(IDS)
        ["id('')", "id(' \t\r\n')", "id(//missing)", "id('c')", "id('A')"].each do |path|
          document.xpath_nodes(path).size.should eq(0), path
        end
        # An empty value of type ID is not a name, and no list holds it.
        unnamed = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r><e k=""/></r>))
        ["id('')", "id(' ')", "id('a  b')"].each { |path| unnamed.xpath_nodes(path).size.should eq(0), path }
        Mica::XML.parse(%(<r><e id="a" xml:id="a"/></r>)).xpath_nodes("id('a')").should be_empty
        Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e id CDATA #IMPLIED>]><r><e id="a"/></r>)).xpath_nodes("id('a')").should be_empty
      end
    end

    context "just past the boundary: no argument, and two" do
      it "refuses the call" do
        document = Mica::XML.parse(IDS)
        {"id()" => 0_u8, "id('a', 'b')" => 2_u8}.each do |path, count|
          expect_raises(Mica::XML::XPathError, %(Wrong number of arguments (#{count}) for id() in XPath "#{path}")) { document.xpath(path) }
        end
      end
    end
  end

  describe "lang()" do
    it_satisfies "XPATH10-4.3-lang", "reads the nearest xml:lang" do
      document = Mica::XML.parse(LANGUAGES)
      {"en" => 1_u8, "EN-us" => 1_u8, "en-GB" => 0_u8, "en-USA" => 0_u8, "e" => 0_u8, "en-" => 0_u8, "fr" => 0_u8, "" => 1_u8}.each do |language, count|
        document.xpath_nodes("//p[lang('#{language}')]").size.should eq(count), language
      end
      document.xpath_nodes("//q[lang('en')]").should be_empty
      document.xpath_nodes("//q[lang('fr')]").size.should eq 1
    end

    it_satisfies "XPATH10-4.3-lang", "starts from any kind of node" do
      document = Mica::XML.parse(%(<!--o--><r xml:lang="en">t<![CDATA[c]]><!--c--><?p d?><p n="1"/></r>))
      ["/r", "/r/text()", "/r/comment()", "/r/processing-instruction()", "/r/p", "/r/p/@n", "/r/@*"].each do |path|
        document.xpath("count(#{path}[lang('en')])").should eq(1.0), path
      end
      document.xpath("lang('en')").should be_false
      document.xpath("count(/comment()[lang('en')])").should eq 0.0
      Mica::XML.parse("<r/>").xpath("boolean(/r[lang('en')])").should be_false
    end

    it_satisfies "XPATH10-4.3-lang", "converts its argument to a string and gives a boolean" do
      document = Mica::XML.parse(%(<r xml:lang="en"><w>en</w><w>fr</w><p xml:lang="12"/></r>))
      document.xpath("count(//w[lang(//w)])").should eq 2.0
      document.xpath("count(//p[lang(12)])").should eq 1.0
      document.xpath("count(//w[lang(//missing)])").should eq 0.0
      document.xpath("number(boolean(//w[2][lang('en') = true()]))").should eq 1.0
    end

    it "reads its argument at the node, with its position and the number of nodes" do
      document = Mica::XML.parse(%(<r xml:lang="3"><w/><w n="3"/><w n="x"/></r>))
      document.xpath("count(/r/w[lang(position())])").should eq 1.0
      document.xpath("count(/r/w[lang(last())])").should eq 3.0
      document.xpath("count(/r/w[lang(@n)])").should eq 1.0
    end

    it "reads only the lang of the xml namespace" do
      Mica::XML.parse(%(<r lang="en" xmlns:o="urn:o" o:lang="en"/>)).xpath_nodes("/r[lang('en')]").should be_empty
    end

    it "reads xml:lang in a document parsed without namespaces" do
      options = Mica::XML::ParserOptions.new(namespace_aware: false)
      document = Mica::XML.parse(%(<r xml:lang="en"><p lang="fr"/></r>), options)
      document.xpath_nodes("//p[lang('en')]").size.should eq 1
      document.xpath_nodes("//p[lang('fr')]").should be_empty
    end

    it "reads an xml:lang that the DTD gives by default or an edit writes" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST r xml:lang CDATA "en">]><r><p/></r>))
      english = Mica::XML::XPath.compile("//p[lang('en')]")
      count = -> { english.evaluate(document.node).as(Mica::XML::NodeSet).size }
      count.call.should eq 1
      child = document.xpath_nodes("//p")[0]
      child["xml:lang"] = "fr"
      count.call.should eq 0
      child["xml:lang"] = "en-GB"
      count.call.should eq 1
      child["xml:lang"] = ""
      count.call.should eq 0
      child.delete("xml:lang")
      count.call.should eq 1
    end

    it_satisfies "XPATH10-4.3-lang", "agrees with the rule for every nesting of up to four elements" do
      cases = 0_u16
      (1_u8..4_u8).each do |size|
        Indexable.each_cartesian(Array.new(size, [nil, "", "en", "EN-gb", "eng"] of String?)) do |path|
          source = nested(path)
          document = Mica::XML.parse(source)
          elements = document.xpath_nodes("//e").to_a
          ["en", "en-GB", "eng", ""].each do |wanted|
            elements.each_with_index(1) do |element, depth|
              cases += 1_u16
              expected = language_matches?(path.first(depth), wanted)
              element.xpath("lang('#{wanted}')").should eq(expected), "#{wanted.inspect} at depth #{depth} in #{source}"
            end
          end
        end
      end
      cases.should eq 11_720_u16
    end

    context "at the boundary: A and Z, the first and last letters with a case" do
      it "ignores the case" do
        {"A" => "a", "a" => "A", "Z" => "z", "z" => "Z"}.each do |declared, wanted|
          Mica::XML.parse(%(<r xml:lang="#{declared}"/>)).xpath("boolean(/r[lang('#{wanted}')])").should be_true
        end
      end
    end

    context "just past the boundary: the characters beside A to Z, and a letter outside ASCII" do
      it "compares them as written" do
        {"@" => "`", "`" => "@", "[" => "{", "{" => "[", "\u00c9" => "\u00e9"}.each do |declared, wanted|
          document = Mica::XML.parse(%(<r xml:lang="#{declared}"/>))
          document.xpath("boolean(/r[lang('#{wanted}')])").should be_false
          document.xpath("boolean(/r[lang('#{declared}')])").should be_true
        end
      end
    end

    context "just past the boundary: no argument, and two" do
      it "refuses the call" do
        document = Mica::XML.parse(LANGUAGES)
        {"lang()" => 0_u8, "lang('a', 'b')" => 2_u8}.each do |path, count|
          expect_raises(Mica::XML::XPathError, %(Wrong number of arguments (#{count}) for lang() in XPath "#{path}")) { document.xpath(path) }
        end
      end
    end
  end

  # A predicate with these types ignores the position, so the parser may join
  # `//` with the step that has it.
  it "gives id() the type node set and lang() the type boolean" do
    no_arguments = [] of Mica::XML::XPath::Expr
    Mica::XML::XPath::FunctionCall.new("id", no_arguments).static_type.should eq Mica::XML::XPath::StaticType::NodeSet
    Mica::XML::XPath::FunctionCall.new("lang", no_arguments).static_type.should eq Mica::XML::XPath::StaticType::Boolean
  end

  describe "the work budget of both functions" do
    context "at the boundary: a limit of exactly the cost" do
      it_satisfies "MICA-LIMITS", "evaluates the expression" do
        COSTS.each do |source, path, cost, count|
          nodes = Mica::XML::XPath.compile(path).evaluate(Mica::XML.parse(source).node, budget: limit(cost)).as(Mica::XML::NodeSet)
          nodes.size.should eq(count), "#{path} in #{source}"
        end
      end
    end

    context "just past the boundary: a limit one operation below the cost" do
      it_satisfies "MICA-LIMITS", "stops the walk" do
        COSTS.each do |source, path, cost, _|
          document = Mica::XML.parse(source)
          expression = Mica::XML::XPath.compile(path)
          error = expect_raises(Mica::WorkBudgetExceededError, %((allowance #{cost - 1}) in XPath "#{path}")) do
            expression.evaluate(document.node, budget: limit(cost - 1_u16))
          end
          error.allowance.should eq(cost - 1), path
        end
      end
    end
  end
end
