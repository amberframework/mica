require "../spec_helper"

private XML_URI = "http://www.w3.org/XML/1998/namespace"

private NESTED = %(<r xmlns="urn:d" xmlns:a="urn:a" x="1"><c xmlns:a="urn:inner" xmlns:b="urn:b" y="2">t<e xmlns=""/></c><!--z--></r>)

# The document element of NESTED is in a namespace, so paths name it `*`.
private def nested : Mica::XML::Document
  Mica::XML.parse(NESTED)
end

# Returns {prefix, URI} for each node that *path* selects.
private def namespaces(document : Mica::XML::Document, path : String) : Array({String, String})
  document.xpath_nodes(path).map { |node| {node.name, node.content} }.to_a
end

# The declarations of one element in the walk: the value of `xmlns` and the
# value of `xmlns:a`, nil for a declaration that is not there.
private alias Declarations = {String?, String?}

private def write(path : Array(Declarations)) : String
  String.build do |io|
    # Only XML 1.1 can take a prefix out of scope.
    io << %(<?xml version="1.1"?>) if path.any? { |_, prefixed| prefixed == "" }
    path.each do |default, prefixed|
      io << "<e"
      io << %( xmlns="#{default}") if default
      io << %( xmlns:a="#{prefixed}") if prefixed
      io << '>'
    end
    path.size.times { io << "</e>" }
  end
end

# The namespace nodes of the innermost element of *path*, from the text of
# XPath 1.0 section 5.4: `xml`; every prefix declared on the element or an
# ancestor "unless the element itself or a nearer ancestor redeclares the
# prefix"; and the default namespace when the nearest `xmlns` is not empty.
private def expected(path : Array(Declarations)) : Hash(String, String)
  scope = {"xml" => XML_URI}
  if (default = path.compact_map(&.[0]).last?) && !default.empty?
    scope[""] = default
  end
  if (prefixed = path.compact_map(&.[1]).last?) && !prefixed.empty?
    scope["a"] = prefixed
  end
  scope
end

private def limit(operations : Int32) : Mica::Core::WorkBudget
  Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
end

describe "Mica::XML::XPath namespace axis" do
  it_satisfies "XPATH10-2.2-axes", "selects the namespaces in scope on an element" do
    document = Mica::XML.parse(%(<r xmlns:a="urn:a" x="1">t<!--c--><?p d?><c xmlns:a="urn:inner"/></r>))
    document.xpath("count(/r/namespace::*)").should eq 2.0
    document.xpath("string(/r/namespace::a)").should eq "urn:a"
    document.xpath("string(/r/c/namespace::a)").should eq "urn:inner"
    namespaces(document, "/r/namespace::*").should eq [{"xml", XML_URI}, {"a", "urn:a"}]
    namespaces(Mica::XML.parse("<r/>"), "/r/namespace::*").should eq [{"xml", XML_URI}]
  end

  it_satisfies "XPATH10-2.2-axes", "is empty for every node that is not an element" do
    document = Mica::XML.parse(%(<r xmlns:a="urn:a" x="1">t<!--c--><?p d?></r>))
    ["(/)", "/r/@x", "/r/text()", "/r/comment()", "/r/processing-instruction()", "/r/namespace::a"].each do |path|
      document.xpath_nodes(path).size.should eq(1), path
      document.xpath("count(#{path}/namespace::node())").should eq(0.0), path
    end
  end

  it "is empty in a document parsed without namespaces" do
    options = Mica::XML::ParserOptions.new(namespace_aware: false)
    document = Mica::XML.parse(%(<r xmlns:a="urn:a"/>), options)
    document.xpath("count(/r/namespace::node())").should eq 0.0
    document.xpath("count(/r/@xmlns:a)").should eq 1.0
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "ends the scope of a prefix with an empty URI" do
    default = Mica::XML.parse(%(<r xmlns="urn:d"><c xmlns=""><c/></c></r>))
    namespaces(default, "/*/namespace::*").should eq [{"xml", XML_URI}, {"", "urn:d"}]
    namespaces(default, "//c/namespace::*").should eq [{"xml", XML_URI}, {"xml", XML_URI}]
    prefixed = Mica::XML.parse(%(<?xml version="1.1"?><r xmlns:a="urn:a"><c xmlns:a=""><c xmlns:a="urn:b"/></c></r>))
    namespaces(prefixed, "/r/c/namespace::*").should eq [{"xml", XML_URI}]
    namespaces(prefixed, "/r/c/c/namespace::a").should eq [{"a", "urn:b"}]
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "has one node for xml, also when the document declares it" do
    document = Mica::XML.parse(%(<r xmlns:xml="#{XML_URI}" xmlns:a="urn:a"/>))
    namespaces(document, "/r/namespace::*").should eq [{"xml", XML_URI}, {"a", "urn:a"}]
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "tests the prefix as the name of the node" do
    document = nested
    prefixes = {"p" => "urn:a", "a" => "urn:a"}
    {"namespace::a" => 1, "namespace::xml" => 1, "namespace::*" => 4, "namespace::node()" => 4, "namespace::none" => 0,
     "namespace::xmlns" => 0, "namespace::p:a" => 0, "namespace::p:*" => 0, "namespace::text()" => 0,
     "namespace::comment()" => 0, "namespace::processing-instruction()" => 0,
     "namespace::a/self::a" => 0, "namespace::a/self::*" => 0, "namespace::a/self::node()" => 1}.each do |step, count|
      document.xpath("count(/*/*/#{step})", prefixes).should eq(count.to_f), step
    end
    expect_raises(Mica::XML::XPathError, "Undefined namespace prefix 'q'") { document.xpath("/*/namespace::q:a", prefixes) }
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "gives each element its own nodes" do
    document = Mica::XML.parse(%(<r xmlns:a="urn:a"><c/><c/></r>))
    document.xpath("count(//namespace::a)").should eq 3.0
    document.xpath("count(//namespace::a/..)").should eq 3.0
    document.xpath("count(/r/namespace::a | /r/namespace::a | /r/c/../namespace::a)").should eq 1.0
    first, second = document.xpath_nodes("//c/namespace::a").to_a
    first.should_not eq second
    first.should eq document.xpath_nodes("//c[1]/namespace::a")[0]
    first.hash.should eq document.xpath_nodes("//c[1]/namespace::a")[0].hash
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "stands after its element and before the attributes" do
    document = nested
    names = "//@* | //namespace::* | //*"
    order = ["r", "xml", "", "a", "x", "c", "xml", "a", "b", "", "y", "e", "xml", "a", "b"]
    document.xpath_nodes(names).map(&.name).to_a.should eq order
    # The same order once the arena is no longer in document order.
    comment = document.xpath_nodes("//comment()")[0]
    comment.unlink
    document.xpath_nodes(names).map(&.name).to_a.should eq order
    document.xpath_nodes("/*/*/namespace::*[2] | /*/*/namespace::*[last()] | /*/@x").map(&.name).to_a.should eq ["x", "a", ""]
  end

  it_satisfies "XPATH10-2.2-axes", "walks every axis from a namespace node" do
    document = nested
    from = "/*/*/namespace::b"
    {"self::node()" => 1, "parent::*" => 1, "ancestor::node()" => 3, "ancestor-or-self::node()" => 4,
     "descendant-or-self::node()" => 1, "descendant::node()" => 0, "child::node()" => 0, "attribute::*" => 0,
     "namespace::*" => 0, "following-sibling::node()" => 0, "preceding-sibling::node()" => 0,
     "following::node()" => 3, "preceding::node()" => 0}.each do |step, count|
      document.xpath("count(#{from}/#{step})").should eq(count.to_f), step
    end
    # The same axes from many namespace nodes at once.
    {"parent::*" => 3, "ancestor::node()" => 4, "descendant-or-self::node()" => 10, "following::node()" => 4,
     "preceding::node()" => 1, "following-sibling::node()" => 0}.each do |step, count|
      document.xpath("count(//namespace::*/#{step})").should eq(count.to_f), step
    end
    document.xpath("name(#{from}/..)").should eq "c"
  end

  it_satisfies "XPATH10-5.4-namespace-nodes", "answers the core functions" do
    document = nested
    document.xpath("name(/*/namespace::a)").should eq "a"
    document.xpath("local-name(/*/namespace::a)").should eq "a"
    document.xpath("namespace-uri(/*/namespace::a)").should eq ""
    document.xpath("name(/*/namespace::*[name() = ''])").should eq ""
    document.xpath("string(/*/namespace::*[name() = ''])").should eq "urn:d"
    document.xpath("string(/*/namespace::xml)").should eq XML_URI
    document.xpath("count(//*[namespace::* = 'urn:inner'])").should eq 2.0
    document.xpath("boolean(/*/namespace::none)").should be_false
    language = Mica::XML.parse(%(<r xml:lang="en"/>))
    language.xpath("count(/r/namespace::xml[lang('en')])").should eq 1.0
  end

  describe "as a Mica::XML::Node" do
    it "reads as the prefix, the URI and the element" do
      document = nested
      node = document.xpath_nodes("/*/*/namespace::a")[0]
      node.type.should eq Mica::XML::Node::Type::NAMESPACE_DECL
      {node.name, node.qualified_name, node.content, node.xpath_string_value}.should eq({"a", "a", "urn:inner", "urn:inner"})
      {node.prefix, node.namespace_uri, node["a"]?}.should eq({nil, nil, nil})
      node.parent.should eq document.xpath_nodes("/*/*")[0]
      {node.next, node.previous, node.next_element, node.previous_element, node.first_element_child}.should eq({nil, nil, nil, nil, nil})
      node.children.should be_empty
      node.namespace_definitions.should be_empty
      node.namespace_scopes.map(&.prefix).should eq ["a", "b", nil]
      node.to_xml.should eq %( xmlns:a="urn:inner")
      node.inspect.should eq %(#<Mica::XML::Node NAMESPACE_DECL name="a" content="urn:inner">)
    end

    it "reads as xmlns for the default namespace, and as xml without a declaration" do
      default, implicit = {"''", "'xml'"}.map { |name| nested.xpath_nodes("/*/namespace::*[name() = #{name}]")[0] }
      {default.name, default.content, default.to_xml}.should eq({"", "urn:d", %( xmlns="urn:d")})
      {implicit.name, implicit.content, implicit.to_xml}.should eq({"xml", XML_URI, %( xmlns:xml="#{XML_URI}")})
      implicit.parent.try(&.name).should eq "r"
      implicit.inspect.should eq %(#<Mica::XML::Node NAMESPACE_DECL name="xml" content="#{XML_URI}">)
    end

    it "refuses edits and leaves the document as it was" do
      document = nested
      ["a", "xml"].each do |prefix|
        node = document.xpath_nodes("/*/namespace::#{prefix}")[0]
        expect_raises(Mica::Error, "Cannot set the name of a NAMESPACE_DECL node") { node.name = "z" }
        expect_raises(Mica::Error, "Cannot set the content of a NAMESPACE_DECL node") { node.content = "urn:z" }
        expect_raises(Mica::Error, "Only elements have attributes") { node["z"] = "1" }
        expect_raises(Mica::Error, "Cannot unlink a NAMESPACE_DECL node") { node.unlink }
        node.delete("x").should be_nil
      end
      document.root.to_s.should eq nested.root.to_s
    end

    it "is a context node" do
      document = nested
      ["a", "xml"].each do |prefix|
        node = document.xpath_nodes("/*/*/namespace::#{prefix}")[0]
        node.xpath_string("name(..)").should eq "c"
        node.xpath_string("name()").should eq prefix
        node.xpath_string(".").should eq node.content
        node.xpath_float("count(. | ../namespace::#{prefix})").should eq 1.0
        node.xpath_bool("../namespace::b").should be_true
        node.xpath_nodes(".")[0].should eq node
      end
    end

    it "is the value of a variable" do
      document = nested
      values = {"n" => document.xpath_nodes("//namespace::a | /*").as(Mica::XML::XPath::Value)}
      document.xpath("count($n)", nil, values).should eq 4.0
      document.xpath("count($n | //namespace::a)", nil, values).should eq 4.0
      document.xpath_nodes("$n", nil, values).map(&.name).to_a.should eq ["r", "a", "a", "a"]
      expect_raises(Mica::XML::XPathError, "Variable $n holds nodes from another document") do
        nested.xpath("$n", nil, values)
      end
    end
  end

  # An evaluation keeps the namespace nodes it has met; the next one reads
  # the document again.
  it "sees every kind of edit between two evaluations of one expression" do
    document = Mica::XML.parse(%(<r xmlns:a="urn:a"><c/><d xmlns:b="urn:b"/></r>))
    expression = Mica::XML::XPath.compile("//c/namespace::*")
    read = -> { expression.evaluate(document.node).as(Mica::XML::NodeSet).map { |node| {node.name, node.content} }.to_a }
    child, sibling = document.xpath_nodes("/r/*").to_a
    held = document.xpath_nodes("//c/namespace::a")[0]
    read.call.should eq [{"xml", XML_URI}, {"a", "urn:a"}]
    child["xmlns:n"] = "urn:n"
    read.call.should eq [{"xml", XML_URI}, {"n", "urn:n"}, {"a", "urn:a"}]
    held.xpath_string("name(.)").should eq "a"
    child["xmlns:a"] = "urn:near"
    read.call.should eq [{"xml", XML_URI}, {"n", "urn:n"}, {"a", "urn:near"}]
    held.content.should eq "urn:a"
    expect_raises(Mica::XML::XPathError, %(The namespace node "a" is no longer in scope on its element)) { held.xpath(".") }
    child.name = "z"
    read.call.should be_empty
    sibling.name = "c"
    read.call.should eq [{"xml", XML_URI}, {"b", "urn:b"}, {"a", "urn:a"}]
    sibling.unlink
    read.call.should be_empty
  end

  # The model is `expected`, written from the text of the specification.
  it_satisfies "XPATH10-5.4-namespace-nodes", "agrees with section 5.4 for every nesting of up to three elements" do
    states = [nil, "urn:1", "urn:2", ""].flat_map { |default| [nil, "urn:3", "urn:4", ""].map { |prefixed| {default, prefixed} } }
    cases = 0_u16
    (1..3).each do |size|
      Indexable.each_cartesian(Array.new(size, states)) do |path|
        cases += 1_u16
        source = write(path)
        document = Mica::XML.parse(source)
        document.xpath_nodes("//*").each_with_index(1) do |element, depth|
          found = element.xpath_nodes("namespace::*").map { |node| {node.name, node.content} }.to_a
          found.first.should eq({"xml", XML_URI}), source
          found.sort.should eq(expected(path.first(depth)).to_a.sort), source
        end
        total = (1..size).sum { |depth| expected(path.first(depth)).size }
        document.xpath("count(//namespace::*)").should eq(total.to_f), source
      end
    end
    cases.should eq 4_368_u16
  end

  # Each limit is the exact cost: the walk of 100 ancestors, the 100
  # declarations of one element, and the sort of a union.
  it_satisfies "MICA-LIMITS", "stops one operation short of the walk to the declarations" do
    deep = "#{"<e>" * 99}<f/>#{"</e>" * 99}"
    wide = "<f#{String.build { |io| 100.times { |number| io << " xmlns:p#{number}='urn:#{number}'" } }}/>"
    { {deep, "//f/namespace::*", 215}, {wide, "/f/namespace::*", 1_295}, {wide, "/f/namespace::* | /f", 5_691} }.each do |source, path, operations|
      document = Mica::XML.parse(source)
      expression = Mica::XML::XPath.compile(path)
      expression.evaluate(document.node, budget: limit(operations))
      expect_raises(Mica::WorkBudgetExceededError) { expression.evaluate(document.node, budget: limit(operations - 1)) }
    end
  end
end
