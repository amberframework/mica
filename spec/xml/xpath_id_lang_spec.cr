require "../spec_helper"

private IDS = <<-XML
  <!DOCTYPE r [<!ATTLIST e k ID #IMPLIED n CDATA #IMPLIED><!ATTLIST f k CDATA #IMPLIED>]>
  <r><e k="a" n="c">1</e><e k="b">2<e k="d">3</e></e><f k="c"/><ref>b  x</ref><ref>a</ref></r>
  XML

private def ids(document : Mica::XML::Document, path : String) : Array(String?)
  document.xpath_nodes(path).map(&.["k"]?).to_a
end

private LANGUAGES = %(<r xml:lang="en-US"><p n="1">t</p><q xml:lang="fr"/><s xml:lang=""><p n="2"/></s></r>)

# Returns a document of nested elements, one per language in *path*; nil is an
# element without `xml:lang`.
private def nested(path : Array(String?)) : String
  String.build do |io|
    path.each { |language| io << (language ? %(<e xml:lang="#{language}">) : "<e>") }
    path.size.times { io << "</e>" }
  end
end

describe "Mica::XML::XPath id() and lang()" do
  describe "id()" do
    it_satisfies "XPATH10-4.1-id", "selects the elements whose ID is in the list" do
      document = Mica::XML.parse(IDS)
      ids(document, "id('a')").should eq ["a"]
      ids(document, "id('d a')").should eq ["a", "d"]
      ids(document, "id('  b\t\n a b ')").should eq ["a", "b"]
      ids(document, "id('c')").should be_empty
      ids(document, "id('A')").should be_empty
      ids(document, "id('')").should be_empty
      ids(document, "id('a\u00a0b')").should be_empty
    end

    it_satisfies "XPATH10-4.1-id", "reads the names from each node of a node set" do
      document = Mica::XML.parse(IDS)
      ids(document, "id(//ref)").should eq ["a", "b"]
      ids(document, "id(//ref[2])").should eq ["a"]
      ids(document, "id(//missing)").should be_empty
    end

    it_satisfies "XPATH10-4.1-id", "converts a number and a boolean to a string" do
      document = Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e k ID #IMPLIED>]><r><e k="12"/><e k="true"/></r>))
      ids(document, "id(12)").should eq ["12"]
      ids(document, "id(1 = 1)").should eq ["true"]
    end

    it_satisfies "XPATH10-4.1-id", "is a node set in paths, predicates and unions" do
      document = Mica::XML.parse(IDS)
      ids(document, "id('b')/e").should eq ["d"]
      ids(document, "id('a b d')[2]").should eq ["b"]
      ids(document, "id('d') | id('a')").should eq ["a", "d"]
      document.xpath("count(//e[id('zz')])").should eq 0.0
      document.xpath("count(//e[id('a')])").should eq 3.0
      document.xpath("string(id('d'))").should eq "3"
    end

    it "finds nothing without a declared ID" do
      Mica::XML.parse(%(<r><e id="a" xml:id="a"/></r>)).xpath_nodes("id('a')").should be_empty
      Mica::XML.parse(%(<!DOCTYPE r [<!ATTLIST e id CDATA #IMPLIED>]><r><e id="a"/></r>)).xpath_nodes("id('a')").should be_empty
    end

    it "gives a repeated ID to the first element in document order" do
      document = Mica::XML.parse(IDS)
      last = document.xpath_nodes("//e[@k = 'd']")[0]
      last["k"] = "a"
      document.xpath_nodes("id('a')").map(&.text).to_a.should eq ["1"]
      document.xpath_nodes("//e[@k = 'a']")[0]["k"] = "z"
      document.xpath_nodes("id('a')").map(&.text).to_a.should eq ["3"]
    end
  end

  describe "lang()" do
    it_satisfies "XPATH10-4.3-lang", "reads the nearest xml:lang" do
      document = Mica::XML.parse(LANGUAGES)
      {"en" => 1, "EN-us" => 1, "en-GB" => 0, "en-USA" => 0, "e" => 0, "en-" => 0, "fr" => 0, "" => 1}.each do |language, count|
        document.xpath_nodes("//p[lang('#{language}')]").size.should eq(count), language
      end
      document.xpath_nodes("//q[lang('en')]").should be_empty
      document.xpath_nodes("//q[lang('fr')]").size.should eq 1
    end

    it_satisfies "XPATH10-4.3-lang", "starts from any kind of node" do
      document = Mica::XML.parse(LANGUAGES)
      document.xpath("count(//p/@n[lang('en')])").should eq 1.0
      document.xpath("count(//text()[lang('en')])").should eq 1.0
      document.xpath("lang('en')").should be_false
      Mica::XML.parse("<r/>").xpath("boolean(/r[lang('en')])").should be_false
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

    # Rule: the innermost element that has xml:lang decides, and it matches a
    # language that is equal to it or that continues with a hyphen.
    it_satisfies "XPATH10-4.3-lang", "agrees with the rule for every nesting of up to four elements" do
      cases = 0_u16
      (1..4).each do |size|
        Indexable.each_cartesian(Array.new(size, [nil, "", "en", "EN-gb", "eng"] of String?)) do |path|
          source = nested(path)
          document = Mica::XML.parse(source)
          nearest = path.compact.last?.try(&.downcase)
          ["en", "en-GB", "eng", ""].each do |wanted|
            cases += 1_u16
            expected = !nearest.nil? && (nearest == wanted.downcase || nearest.starts_with?("#{wanted.downcase}-"))
            document.xpath("boolean(//e[not(e)][lang('#{wanted}')])").should eq(expected), "#{wanted.inspect} in #{source}"
          end
        end
      end
      cases.should eq 3_120_u16
    end
  end

  it "takes exactly one argument" do
    document = Mica::XML.parse("<r/>")
    ["id()", "id('a', 'b')", "lang()", "lang('a', 'b')"].each do |path|
      expect_raises(Mica::XML::XPathError, "Wrong number of arguments") { document.xpath(path) }
    end
  end

  it_satisfies "MICA-LIMITS", "charges the walk of both functions" do
    document = Mica::XML.parse(%(<!DOCTYPE e [<!ATTLIST e k ID #IMPLIED>]><e xml:lang="en">#{"<e>" * 99}<f/>#{"</e>" * 100}))
    # Each limit admits the cheap neighbor and ends within the walk of 100 elements.
    { {"id('b')", "'b'", 100}, {"//f[lang('en')]", "//f[true()]", 250} }.each do |path, neighbor, operations|
      limit = Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
      Mica::XML::XPath.compile(neighbor).evaluate(document.node, budget: limit)
      expression = Mica::XML::XPath.compile(path)
      expression.evaluate(document.node)
      expect_raises(Mica::WorkBudgetExceededError) { expression.evaluate(document.node, budget: limit) }
    end
  end
end
