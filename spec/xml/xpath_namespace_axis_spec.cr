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

# Two attributes come from edits, so they are stored after the nodes they precede.
private def edited : Mica::XML::Document
  document = Mica::XML.parse(%(<r><a/><b n="u"/></r>))
  document.xpath_nodes("/r/a")[0]["k"] = "v"
  document.xpath_nodes("/r")[0]["z"] = "v"
  document
end

# The two namespace nodes of the document element that no prefix names in its text.
private def default_and_xml(document : Mica::XML::Document) : {Mica::XML::Node, Mica::XML::Node}
  {document.xpath_nodes("/*/namespace::*[name() = '']")[0], document.xpath_nodes("/*/namespace::xml")[0]}
end

private DEEP  = "#{"<e>" * 99}<f/>#{"</e>" * 99}"
private THREE = "<r><a/><b/><c/></r>"
private WIDE  = "<f#{String.build { |io| 100.times { |number| io << " xmlns:p#{number}='urn:#{number}'" } }}/>"

# The document, the path, its cost in operations and the number of nodes it selects.
private COSTS = [
  {DEEP, "//*[not(*)]/namespace::*", 811_u16, 1_u8},
  {WIDE, "/*/namespace::*", 1_291_u16, 101_u8},
  {WIDE, "/*/namespace::* | /*", 5_683_u16, 102_u8},
  # Only a union with a namespace node looks for one.
  {THREE, "/* | /*/*", 27_u16, 4_u8},
  # The following axis starts from each element once.
  {THREE, "/*/*/namespace::*/following::*", 161_u16, 2_u8},
]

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
# Section 5.4 leaves their order open; in Mica the nearest declaration comes
# first, and those of one element come as they are written.
private def expected(path : Array(Declarations)) : Array({String, String})
  list_of_nearest = [] of {UInt8, String, String}
  { {"", path.map(&.[0])}, {"a", path.map(&.[1])} }.each do |prefix, list_of_uris|
    next unless last = list_of_uris.rindex { |uri| !uri.nil? }
    uri = list_of_uris[last].to_s
    list_of_nearest << {(path.size - 1 - last).to_u8, prefix, uri} unless uri.empty?
  end
  [{"xml", XML_URI}] + list_of_nearest.sort.map { |_, prefix, uri| {prefix, uri} }
end

private def limit(operations : UInt16) : Mica::Core::WorkBudget
  Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
end

describe "Mica::XML::XPath namespace axis" do
  it_satisfies "XPATH10-2.2-axes", "selects the namespaces in scope on an element" do
    document = Mica::XML.parse(%(<r xmlns:a="urn:a" x="1">t<!--c--><?p d?><c xmlns:a="urn:inner"/></r>))
    document.xpath("count(/r/namespace::*)").should eq 2.0
    document.xpath("string(/r/namespace::a)").should eq "urn:a"
    document.xpath("string(/r/c/namespace::a)").should eq "urn:inner"
    namespaces(document, "/r/namespace::*").should eq [{"xml", XML_URI}, {"a", "urn:a"}]
  end

  context "at the boundary: an element without a declaration around it" do
    it_satisfies "XPATH10-5.4-namespace-nodes", "has the one node for xml" do
      namespaces(Mica::XML.parse("<r/>"), "/r/namespace::*").should eq [{"xml", XML_URI}]
    end
  end

  context "just past the boundary: a prefix that is not in scope, and an axis that does not exist" do
    it_satisfies "XPATH10-2.2-axes", "selects nothing for the prefix and refuses the axis" do
      document = Mica::XML.parse(%(<r><c xmlns:a="urn:a"/></r>))
      document.xpath("count(/r/namespace::a)").should eq 0.0
      expect_raises(Mica::XML::XPathError, %(Unknown axis "namespaces" in XPath "/r/namespaces::*")) do
        document.xpath("/r/namespaces::*")
      end
    end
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
    {"namespace::a" => 1.0, "namespace::xml" => 1.0, "namespace::*" => 4.0, "namespace::node()" => 4.0, "namespace::none" => 0.0,
     "namespace::xmlns" => 0.0, "namespace::p:a" => 0.0, "namespace::p:*" => 0.0, "namespace::text()" => 0.0,
     "namespace::comment()" => 0.0, "namespace::processing-instruction()" => 0.0,
     "namespace::a/self::a" => 0.0, "namespace::a/self::*" => 0.0, "namespace::a/self::node()" => 1.0}.each do |step, count|
      document.xpath("count(/*/*/#{step})", prefixes).should eq(count), step
    end
    # A namespace node is in no namespace, which is what the empty URI names.
    {"namespace::p:a" => 1.0, "namespace::p:none" => 0.0, "namespace::p:*" => 4.0}.each do |step, count|
      document.xpath("count(/*/*/#{step})", {"p" => ""}).should eq(count), step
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
    {"self::node()" => 1.0, "parent::*" => 1.0, "ancestor::node()" => 3.0, "ancestor-or-self::node()" => 4.0,
     "descendant-or-self::node()" => 1.0, "descendant::node()" => 0.0, "child::node()" => 0.0, "attribute::*" => 0.0,
     "namespace::*" => 0.0, "following-sibling::node()" => 0.0, "preceding-sibling::node()" => 0.0,
     "following::node()" => 3.0, "preceding::node()" => 0.0}.each do |step, count|
      document.xpath("count(#{from}/#{step})").should eq(count), step
    end
    # The same axes from many namespace nodes at once.
    {"parent::*" => 3.0, "ancestor::node()" => 4.0, "descendant-or-self::node()" => 10.0, "following::node()" => 4.0,
     "preceding::node()" => 1.0, "following-sibling::node()" => 0.0}.each do |step, count|
      document.xpath("count(//namespace::*/#{step})").should eq(count), step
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
      node.xpath_string_value.should eq "urn:inner"
      {node.prefix, node.namespace_uri, node["a"]?}.should eq({nil, nil, nil})
      node.parent.should eq document.xpath_nodes("/*/*")[0]
      {node.next, node.previous, node.next_element, node.previous_element, node.first_element_child}.should eq({nil, nil, nil, nil, nil})
      node.children.should be_empty
      node.namespace_definitions.should be_empty
      node.namespace_scopes.map(&.prefix).should eq ["a", "b", nil]
      node.to_xml.should eq %( xmlns:a="urn:inner")
      document.xpath_nodes("/*/@*")[0].to_xml.should eq %( x="1")
    end

    it "reads as xmlns for the default namespace, and as xml without a declaration" do
      default, implicit = default_and_xml(nested)
      default.to_xml.should eq %( xmlns="urn:d")
      implicit.to_xml.should eq %( xmlns:xml="#{XML_URI}")
      implicit.parent.try(&.name).should eq "r"
    end

    it "refuses edits and leaves the document as it was" do
      document = nested
      ["a", "xml"].each do |prefix|
        node = document.xpath_nodes("/*/namespace::#{prefix}")[0]
        expect_raises(Mica::Error, "Cannot set the name of a NAMESPACE_DECL node") { node.name = "z" }
        expect_raises(Mica::Error, "Cannot set the content of a NAMESPACE_DECL node") { node.content = "urn:z" }
        expect_raises(Mica::Error, "Only elements have attributes") { node["z"] = "1" }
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
        node.xpath_float("count(..)").should eq 1.0
        node.xpath_float("count(. | ../namespace::#{prefix})").should eq 1.0
        node.xpath_bool("../namespace::b").should be_true
        node.xpath_nodes(".")[0].should eq node
      end
    end

    # Section 5.7: a text node holds as much character data as possible, so a
    # CDATA section after text belongs to the node that starts before it.
    it "is node 1 of 1, and the whole run of text when it is a part of one" do
      part = Mica::XML.parse("<r>a<![CDATA[b]]></r>").xpath_nodes("/r")[0].children[1]
      part.cdata?.should be_true
      [part, nested.xpath_nodes("/*/namespace::a")[0]].each do |node|
        node.xpath("position()").should eq 1.0
        node.xpath("last()").should eq 1.0
        node.xpath_string("concat(position(), ' of ', last())").should eq "1 of 1"
        node.xpath_float("10 * position() + last()").should eq 11.0
        node.xpath_bool("position() = 1").should be_true
        node.xpath_bool("last() = 1").should be_true
      end
      part.xpath("string(.)").should eq "ab"
      part.xpath_string(".").should eq "ab"
      part.xpath_float("string-length(.)").should eq 2.0
      part.xpath_bool(". = 'ab'").should be_true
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
        elements = document.xpath_nodes("//*").to_a
        elements.size.should eq(size), source
        in_document_order = [] of {String, String}
        elements.each_with_index do |element, index|
          list_of_nodes = element.xpath_nodes("namespace::*").to_a
          list_of_nodes.map { |node| {node.name, node.content} }.should eq(expected(path.first(index + 1))), source
          list_of_nodes.all? { |node| node.parent == element }.should be_true, source
          in_document_order << {"e", ""}
          in_document_order.concat(expected(path.first(index + 1)))
        end
        document.xpath_nodes("//namespace::* | //*").map { |node| {node.name, node.content} }.to_a.should eq(in_document_order), source
      end
    end
    cases.should eq 4_368_u16
  end

  # Each limit is the exact cost: the walk of 100 ancestors, the 100
  # declarations of one element, and the sort of a union. The paths name no
  # element, because the cost of a name depends on the hash seed of the process.
  describe "the work budget" do
    context "at the boundary: a limit of exactly the cost" do
      it_satisfies "MICA-LIMITS", "evaluates the expression" do
        COSTS.each do |source, path, cost, size|
          document = Mica::XML.parse(source)
          nodes = Mica::XML::XPath.compile(path).evaluate(document.node, budget: limit(cost)).as(Mica::XML::NodeSet)
          nodes.size.should eq(size), path
        end
      end

      # An attribute that an edit adds is stored last, so the first evaluation
      # after the edit reads the order of the 7 nodes again: 28 operations.
      it "keeps document order after an edit, and charges for reading the order again once" do
        path = "/*/*/namespace::* | /*/*/@*"
        expression = Mica::XML::XPath.compile(path)
        expect_raises(Mica::WorkBudgetExceededError, %((allowance 374) in XPath "#{path}")) do
          expression.evaluate(edited.node, budget: limit(374_u16))
        end
        document = edited
        [375_u16, 347_u16].each do |cost|
          nodes = expression.evaluate(document.node, budget: limit(cost)).as(Mica::XML::NodeSet)
          nodes.map(&.name).to_a.should eq ["xml", "k", "xml", "n"]
        end
      end
    end

    context "just past the boundary: a limit one operation below the cost" do
      it_satisfies "MICA-LIMITS", "stops the evaluation" do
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

# The readers of `Node`, for a node of the namespace axis. The smallest case is
# the prefix `xml`, which has a node without a declaration; one step further, the
# node refuses what only a node of the document can do.
describe Mica::XML::Node do
  describe "#==" do
    it "is true for the same namespace of the same element" do
      document = nested
      document.xpath_nodes("//namespace::b")[0].should eq document.xpath_nodes("/*/*/namespace::b")[0]
    end

    context "at the boundary: the node for xml of one element" do
      it "is true" do
        document = nested
        document.xpath_nodes("/*/namespace::xml")[0].should eq document.xpath_nodes("//namespace::xml")[0]
      end
    end

    context "just past the boundary: the same declaration on another element or in another document" do
      it "is false" do
        document = nested
        first, second = document.xpath_nodes("//namespace::b").to_a
        (first == second).should be_false
        (first == nested.xpath_nodes("//namespace::b")[0]).should be_false
        first.hash.should_not eq second.hash
      end

      it "is false for another namespace of the same element" do
        implicit, declared = nested.xpath_nodes("/*/namespace::xml | /*/namespace::a").to_a
        (implicit == declared).should be_false
        implicit.hash.should_not eq declared.hash
      end

      it "is a node that another document refuses" do
        document = nested
        expect_raises(Mica::XML::XPathError, "Variable $n holds nodes from another document") do
          nested.xpath("$n", nil, {"n" => document.xpath_nodes("//namespace::b").as(Mica::XML::XPath::Value)})
        end
      end
    end
  end

  describe "#type" do
    it "is NAMESPACE_DECL" do
      nested.xpath_nodes("/*/namespace::a")[0].type.should eq Mica::XML::Node::Type::NAMESPACE_DECL
    end

    context "at the boundary: the node for xml, which has no declaration" do
      it "is NAMESPACE_DECL too" do
        nested.xpath_nodes("/*/namespace::xml")[0].type.should eq Mica::XML::Node::Type::NAMESPACE_DECL
      end
    end

    context "just past the boundary: the next node in document order, an attribute" do
      it "is ATTRIBUTE_NODE, which can be unlinked" do
        attribute = nested.xpath_nodes("/*/@x")[0]
        attribute.type.should eq Mica::XML::Node::Type::ATTRIBUTE_NODE
        attribute.unlink
        expect_raises(Mica::Error, "Cannot unlink a NAMESPACE_DECL node") { nested.xpath_nodes("/*/namespace::a")[0].unlink }
      end
    end
  end

  describe "#name" do
    it "is the prefix" do
      nested.xpath_nodes("/*/namespace::a")[0].name.should eq "a"
    end

    context "at the boundary: the default namespace and xml" do
      it "is empty, and xml" do
        default_and_xml(nested).map(&.name).should eq({"", "xml"})
      end
    end

    context "just past the boundary: a new name" do
      it "is refused, and the prefix stays" do
        node = nested.xpath_nodes("/*/namespace::a")[0]
        expect_raises(Mica::Error, "Cannot set the name of a NAMESPACE_DECL node") { node.name = "z" }
        node.name.should eq "a"
      end
    end
  end

  describe "#qualified_name" do
    it "is the prefix, without xmlns" do
      nested.xpath_nodes("/*/namespace::a")[0].qualified_name.should eq "a"
    end

    context "at the boundary: the default namespace and xml" do
      it "is empty, and xml" do
        default_and_xml(nested).map(&.qualified_name).should eq({"", "xml"})
      end
    end

    context "just past the boundary: a new name" do
      it "is refused, and the prefix stays" do
        node = nested.xpath_nodes("/*/namespace::a")[0]
        expect_raises(Mica::Error, "Cannot set the name of a NAMESPACE_DECL node") { node.name = "b:z" }
        node.qualified_name.should eq "a"
      end
    end
  end

  describe "#content" do
    it "is the URI" do
      nested.xpath_nodes("/*/*/namespace::a")[0].content.should eq "urn:inner"
    end

    context "at the boundary: the default namespace and xml" do
      it "is their URI" do
        default_and_xml(nested).map(&.content).should eq({"urn:d", XML_URI})
      end
    end

    context "just past the boundary: a new URI" do
      it "is refused, and the URI stays" do
        node = nested.xpath_nodes("/*/namespace::a")[0]
        expect_raises(Mica::Error, "Cannot set the content of a NAMESPACE_DECL node") { node.content = "urn:z" }
        node.content.should eq "urn:a"
      end
    end
  end

  describe "#unlink" do
    it "takes a node of the document out" do
      document = nested
      document.xpath_nodes("//comment()")[0].unlink
      document.xpath("count(//comment())").should eq 0.0
    end

    context "at the boundary: the attribute beside the namespaces" do
      it "takes it out" do
        document = nested
        document.xpath_nodes("/*/@x")[0].unlink
        document.xpath("count(/*/@x)").should eq 0.0
      end
    end

    context "just past the boundary: a namespace node, with a declaration and without one" do
      it "raises and leaves the document as it was" do
        document = nested
        ["a", "xml"].each do |prefix|
          node = document.xpath_nodes("/*/namespace::#{prefix}")[0]
          expect_raises(Mica::Error, "Cannot unlink a NAMESPACE_DECL node") { node.unlink }
        end
        document.root.to_s.should eq nested.root.to_s
      end
    end
  end

  describe "#inspect" do
    it "shows the prefix and the URI" do
      nested.xpath_nodes("/*/*/namespace::a")[0].inspect.should eq %(#<Mica::XML::Node NAMESPACE_DECL name="a" content="urn:inner">)
    end

    context "at the boundary: the default namespace and xml" do
      it "shows an empty prefix, and xml" do
        default_and_xml(nested).map(&.inspect).should eq({
          %(#<Mica::XML::Node NAMESPACE_DECL name="" content="urn:d">),
          %(#<Mica::XML::Node NAMESPACE_DECL name="xml" content="#{XML_URI}">),
        })
      end
    end

    context "just past the boundary: a node that an edit took out of scope" do
      it "still shows it, and an expression refuses it" do
        document = nested
        node = document.xpath_nodes("//*[not(*)]/namespace::b")[0]
        document.xpath_nodes("//*[not(*)]")[0]["xmlns:b"] = "urn:near"
        node.inspect.should eq %(#<Mica::XML::Node NAMESPACE_DECL name="b" content="urn:b">)
        expect_raises(Mica::XML::XPathError, %(The namespace node "b" is no longer in scope on its element)) { node.xpath(".") }
      end
    end
  end
end
