require "../spec_helper"

# Document order: /, a, b, @c, d, e, f, @g, h.
private SAMPLE = %(<!--a--><b c="1"><d/>e<f g="2"/></b><!--h-->)

private AXES = %w[ancestor ancestor-or-self attribute child descendant descendant-or-self
  following following-sibling namespace parent preceding preceding-sibling self]

# What each axis of AXES selects in SAMPLE, in document order.
private FROM_DOCUMENT_NODE = ["", "/", "", "abh", "abdefh", "/abdefh", "", "", "", "", "", "", "/"]
private FROM_FIRST_NODE    = ["/", "/a", "", "", "", "a", "bdefh", "bh", "", "/", "", "", "a"]
private FROM_ROOT_ELEMENT  = ["/", "/b", "c", "def", "def", "bdef", "h", "h", "xml", "/", "a", "a", "b"]
private FROM_ATTRIBUTE     = ["/bf", "/bfg", "", "", "", "g", "h", "", "", "f", "ade", "", "g"]
private FROM_LAST_NODE     = ["/", "/h", "", "", "", "h", "", "", "", "/", "abdef", "ab", "h"]

# Elements, attributes and processing instructions are named by their name,
# text and comments by their content, and the document node is "/".
private def label(node : Mica::XML::Node) : String
  case node.type
  when .document_node?             then "/"
  when .text_node?, .comment_node? then node.content
  else                                  node.name
  end
end

private def expect_axes(path : String, expected : Array(String)) : Nil
  document = Mica::XML.parse(SAMPLE)
  AXES.zip(expected) do |axis, labels|
    document.xpath_nodes("#{path}/#{axis}::node()").map { |node| label(node) }.join.should eq(labels), "#{axis} from #{path}"
  end
end

# The path, its cost in operations and the number of nodes it selects.
private COSTS = [
  # The document node has nothing before it, so no node is read.
  {"/preceding::node()", 6_u8, 0_u8},
  {"/node()[3]/preceding::node()", 224_u8, 5_u8},
]

private def limit(operations : UInt8) : Mica::Core::WorkBudget
  Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
end

# The kinds of node in the walk. The entry after an element is its one namespace
# node, `xml`. `Attributed` is an element with two attributes, which come next.
private enum Kind : UInt8
  Document
  Element
  Attributed
  Namespace
  Attribute
  Text
  Comment
  Instruction
end

# One node of a model. Its place in the array is its place in document order,
# and in the document it is called "n" and that place.
private record Entry, kind : Kind, parent : UInt8? do
  # Whether the node is beside the tree: neither a child nor a sibling.
  def beside? : Bool
    kind.attribute? || kind.namespace?
  end
end

private alias Model = Array(Entry)

# How the tree of a model is made: parsed; parsed without its attributes, which
# edits then add, so that storage order is not document order; or cut out of
# its document with `unlink`, so that its top is the element.
private enum Origin : UInt8
  Parsed
  Edited
  Unlinked
end

private ADDED_KINDS = [Kind::Element, Kind::Attributed, Kind::Text, Kind::Comment, Kind::Instruction]

private def above?(model : Model, upper : UInt8, lower : UInt8) : Bool
  parent = model[lower].parent
  while parent
    return true if parent == upper
    parent = model[parent].parent
  end
  false
end

# XPath 1.0 section 2.2, from parent links and document order alone.
private def on_axis?(model : Model, axis : String, context : UInt8, node : UInt8) : Bool
  parent = model[context].parent
  return node == context if axis == "self"
  return !parent.nil? && node == parent if axis == "parent"
  return above?(model, node, context) if axis == "ancestor"
  return node == context || above?(model, node, context) if axis == "ancestor-or-self"
  return node == context || on_axis?(model, "descendant", context, node) if axis == "descendant-or-self"
  return model[node].kind.attribute? && model[node].parent == context if axis == "attribute"
  return model[node].kind.namespace? && model[node].parent == context if axis == "namespace"
  # The axes below never hold an attribute or a namespace node.
  return false if model[node].beside?
  sibling = !parent.nil? && model[node].parent == parent && !model[context].beside?
  case axis
  when "child"             then model[node].parent == context
  when "descendant"        then above?(model, context, node)
  when "following"         then node > context && !above?(model, context, node)
  when "following-sibling" then sibling && node > context
  when "preceding"         then node < context && !above?(model, node, context)
  when "preceding-sibling" then sibling && node < context
  else                          raise "No rule for the axis #{axis}"
  end
end

# Whether a node of *kind* can be the next child of *parent*: text stands
# inside an element and never beside other text, and a document has one element.
private def fits?(model : Model, parent : UInt8, kind : Kind) : Bool
  siblings = model.select { |entry| entry.parent == parent && !entry.beside? }
  return false if kind.text? && (parent == 0_u8 || siblings.last?.try(&.kind.text?))
  return true unless parent == 0_u8 && (kind.element? || kind.attributed?)
  siblings.none? { |entry| entry.kind.element? || entry.kind.attributed? }
end

# Every document of one to *size* nodes, namespace nodes and attributes not counted.
private def models(size : UInt8) : Array(Model)
  longest = [[Entry.new(Kind::Document, nil)]]
  all = [] of Model
  size.times do
    longest = longest.flat_map do |model|
      last = model.rindex! { |entry| !entry.beside? }
      parents = [] of UInt8
      open : UInt8? = last.to_u8
      while open
        parents << open unless model[open].kind.in?(Kind::Text, Kind::Comment, Kind::Instruction)
        open = model[open].parent
      end
      parents.flat_map do |parent|
        ADDED_KINDS.select { |kind| fits?(model, parent, kind) }.map do |kind|
          longer = model + [Entry.new(kind, parent)]
          longer << Entry.new(Kind::Namespace, model.size.to_u8) if kind.element? || kind.attributed?
          2.times { longer << Entry.new(Kind::Attribute, model.size.to_u8) } if kind.attributed?
          longer
        end
      end
    end
    all.concat(longest)
  end
  all.select { |model| top_element(model) }
end

private def top_element(model : Model) : UInt8?
  model.index { |entry| entry.parent == 0_u8 && (entry.kind.element? || entry.kind.attributed?) }.try(&.to_u8)
end

private def write(io : IO, model : Model, index : UInt8, attributes : Bool) : Nil
  case model[index].kind
  in .document?    then write_children(io, model, index, attributes)
  in .text?        then io << 'n' << index
  in .comment?     then io << "<!--n" << index << "-->"
  in .instruction? then io << "<?n" << index << "?>"
  in .attribute?, .namespace?
    # An element writes its attributes, and nothing declares `xml`.
  in .element?, .attributed?
    io << "<n" << index
    model.each_with_index do |entry, place|
      io << " n" << place << "='v'" if attributes && entry.parent == index && entry.kind.attribute?
    end
    io << '>'
    write_children(io, model, index, attributes)
    io << "</n" << index << '>'
  end
end

private def write_children(io : IO, model : Model, index : UInt8, attributes : Bool) : Nil
  model.each_with_index do |entry, child|
    write(io, model, child.to_u8, attributes) if entry.parent == index && !entry.beside?
  end
end

# The nodes of a tree in document order. Only XPath gives namespace nodes.
private def collect(node : Mica::XML::Node, into nodes : Array(Mica::XML::Node)) : Nil
  nodes << node
  if node.element?
    nodes.concat(node.xpath_nodes("namespace::node()"))
    nodes.concat(node.attributes)
  end
  node.children.each { |child| collect(child, nodes) }
end

private def nodes_under(top : Mica::XML::Node) : Array(Mica::XML::Node)
  nodes = [] of Mica::XML::Node
  collect(top, nodes)
  nodes
end

# Returns the model as it is after *origin*, the places in it that belong to
# the tree, and the nodes at these places.
private def build(model : Model, origin : Origin) : {Model, Array(UInt8), Array(Mica::XML::Node)}
  places = Array(UInt8).new(model.size, &.to_u8)
  document = Mica::XML.parse(String.build { |io| write(io, model, 0_u8, attributes: !origin.edited?) })
  case origin
  in .parsed?
  in .edited?
    owners = nodes_under(document.node).select(&.element?)
    model.each_with_index do |entry, place|
      owners.find!(&.name.== "n#{entry.parent}")["n#{place}"] = "v" if entry.kind.attribute?
    end
  in .unlinked?
    top = top_element(model) || raise "No element in #{model}"
    element = document.node.children.find!(&.element?)
    element.unlink
    model = model.dup
    model[top] = Entry.new(model[top].kind, nil)
    places.select! { |place| place == top || above?(model, top, place) }
    return {model, places, nodes_under(element)}
  end
  {model, places, nodes_under(document.node)}
end

private def place_of(node : Mica::XML::Node) : UInt8
  return 0_u8 if node.type.document_node?
  if node.type.namespace_decl?
    element = node.parent || raise "A namespace node without an element"
    return place_of(element) + 1_u8
  end
  label(node).lchop('n').to_u8
end

private def places_of(nodes : Mica::XML::XPath::Value) : Array(UInt8)
  nodes.as(Mica::XML::NodeSet).map { |node| place_of(node) }
end

describe "Mica::XML::XPath axes" do
  it_satisfies "XPATH10-2.2-axes", "selects nothing before the document node" do
    document = Mica::XML.parse("<r><e k='a'/><f/></r>")
    document.xpath("count(/preceding::node())").should eq(0.0)
    document.xpath("count(/r/f/preceding::node())").should eq(1.0)
  end

  context "at the boundary: a node with no node before it" do
    it_satisfies "XPATH10-2.2-axes", "walks every axis from the document node" do
      expect_axes("/.", FROM_DOCUMENT_NODE)
    end

    it_satisfies "XPATH10-2.2-axes", "walks every axis from the first node" do
      expect_axes("/comment()[1]", FROM_FIRST_NODE)
    end

    it "selects nothing before an unlinked element" do
      document = Mica::XML.parse("<r><a/><b><c/><d/></b></r>")
      element = document.xpath_nodes("/r/b")[0]
      element.unlink
      element.xpath_nodes("preceding::node()").size.should eq(0_u8)
    end
  end

  context "just past the boundary: a node with one node before it, and with more" do
    it_satisfies "XPATH10-2.2-axes", "walks every axis from the root element" do
      expect_axes("/b", FROM_ROOT_ELEMENT)
    end

    it_satisfies "XPATH10-2.2-axes", "walks every axis from an attribute" do
      expect_axes("/b/f/@g", FROM_ATTRIBUTE)
    end

    it_satisfies "XPATH10-2.2-axes", "walks every axis from the last node" do
      expect_axes("/comment()[2]", FROM_LAST_NODE)
    end

    it "stays inside an unlinked element" do
      document = Mica::XML.parse("<r><a/><b><c/><d/></b></r>")
      element = document.xpath_nodes("/r/b")[0]
      last = document.xpath_nodes("/r/b/d")[0]
      element.unlink
      last.xpath_nodes("preceding::node()").map(&.name).should eq(["c"])
    end
  end

  it_satisfies "XPATH10-2.2-axes", "agrees with section 2.2 from every node of every small document" do
    from_one = 0_u32
    from_two = 0_u32
    partitions = 0_u32
    list_of_models = models(4_u8)
    single = AXES.map { |axis| Mica::XML::XPath.compile("#{axis}::node()") }
    double = AXES.map { |axis| Mica::XML::XPath.compile("$two/#{axis}::node()") }
    list_of_models.each do |written|
      Origin.each do |origin|
        model, places, nodes = build(written, origin)
        nodes.map { |node| place_of(node) }.should eq(places), "#{origin}: #{written}"
        # What each axis holds from each node, by the definition.
        expected = places.map do |context|
          AXES.map { |axis| places.select { |place| on_axis?(model, axis, context, place) } }
        end
        nodes.each_with_index do |node, index|
          results = single.map { |expression| places_of(expression.evaluate(node)) }
          from_one += results.size
          results.should eq(expected[index]), "#{origin}: n#{places[index]} of #{written}"
          next if model[places[index]].beside?
          parts = %w[ancestor descendant following preceding self].flat_map { |axis| results[AXES.index!(axis)] }
          parts.sort.should eq(places.reject { |place| model[place].beside? }), "#{origin}: the parts from n#{places[index]} of #{written}"
          partitions += 1_u32
        end
        # Two nodes at once take another way through the code.
        next if written.count { |entry| !entry.beside? } > 4
        nodes.each_with_index do |first, left|
          (left + 1...nodes.size).each do |right|
            two = {"two" => Mica::XML::NodeSet.new([first, nodes[right]])} of String => Mica::XML::XPath::Value
            double.each_with_index do |expression, axis|
              from_two += 1_u32
              union = (expected[left][axis] | expected[right][axis]).sort!
              places_of(expression.evaluate(first, variables: two)).should eq(union), "#{origin}: #{AXES[axis]} from n#{places[left]} and n#{places[right]} of #{written}"
            end
          end
        end
      end
    end
    {list_of_models.size, from_one, from_two, partitions}.should eq({1_176, 392_470_u32, 119_314_u32, 15_142_u32})
  end

  describe "the work budget of the preceding axis" do
    context "at the boundary: a limit of exactly the cost" do
      it_satisfies "MICA-LIMITS", "evaluates the expression" do
        COSTS.each do |path, cost, count|
          expression = Mica::XML::XPath.compile(path)
          node = Mica::XML.parse(SAMPLE).node
          meter = Mica::Core::WorkMeter.new(limit(UInt8::MAX))
          expression.evaluate(node, meter: meter)
          meter.operations.should eq(cost), path
          expression.evaluate(node, budget: limit(cost)).as(Mica::XML::NodeSet).size.should eq(count), path
        end
      end
    end

    context "just past the boundary: a limit one operation below the cost" do
      it_satisfies "MICA-LIMITS", "stops the walk" do
        COSTS.each do |path, cost, _|
          expression = Mica::XML::XPath.compile(path)
          error = expect_raises(Mica::WorkBudgetExceededError, %((allowance #{cost - 1}) in XPath "#{path}")) do
            expression.evaluate(Mica::XML.parse(SAMPLE).node, budget: limit(cost - 1_u8))
          end
          error.allowance.should eq(cost - 1), path
        end
      end
    end
  end
end
