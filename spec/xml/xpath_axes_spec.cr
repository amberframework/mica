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
  # Three context nodes in the document: they are never sorted by tree.
  {"/node()/preceding::node()", 219_u8, 5_u8},
]

# From a context node in an unlinked tree: that node and a node of the document.
private FROM_TWO_TREES = "(. | /node()/node())/preceding::node()"

private def last_node_of_unlinked_tree : Mica::XML::Node
  element = Mica::XML.parse("<r><a/><b><c/><d/></b></r>").xpath_nodes("/r/b")[0]
  element.unlink
  element.xpath_nodes("d")[0]
end

# From two context nodes in one unlinked tree. Their ways to its top meet in `c`.
private FROM_ONE_TREE = "../node()/preceding::node()"

private def last_node_of_deeper_unlinked_tree : Mica::XML::Node
  element = Mica::XML.parse("<r><a/><b><c><d/><e/></c></b></r>").xpath_nodes("/r/b")[0]
  element.unlink
  element.xpath_nodes("c/e")[0]
end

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

# One document in one of its forms: the model, its places in the order in which
# Mica sorts them (the document first, then the tree that was cut out of it),
# and the nodes at these places. A cut between two texts makes them one text in
# XPath: its place is the first one's, and `held` is the second one's node.
private record Form, name : String, model : Model, places : Array(UInt8), nodes : Array(Mica::XML::Node),
  held : Mica::XML::Node? = nil, held_place : UInt8 = 0_u8 do
  # Each node to start from, with its place in the model.
  def contexts : Array({UInt8, Mica::XML::Node})
    contexts = places.zip(nodes)
    if second_text = held
      contexts << {held_place, second_text}
    end
    contexts
  end
end

private ADDED_KINDS = [Kind::Element, Kind::Attributed, Kind::Text, Kind::Comment, Kind::Instruction]

private def top_of(model : Model, place : UInt8) : UInt8
  while parent = model[place].parent
    place = parent
  end
  place
end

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
  together = top_of(model, context) == top_of(model, node)
  case axis
  when "child"             then model[node].parent == context
  when "descendant"        then above?(model, context, node)
  when "following"         then together && node > context && !above?(model, context, node)
  when "following-sibling" then sibling && node > context
  when "preceding"         then together && node < context && !above?(model, node, context)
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

# Whether the text at *place* is all that its element holds, so that an edit can
# set it.
private def only_child?(model : Model, place : UInt8) : Bool
  model.count { |entry| entry.parent == model[place].parent && !entry.beside? } == 1
end

# With *whole* false, the attributes and each text that is an only child are
# left out: edits add them.
private def write(io : IO, model : Model, index : UInt8, whole : Bool) : Nil
  case model[index].kind
  in .document?    then write_children(io, model, index, whole)
  in .text?        then io << 'n' << index if whole || !only_child?(model, index)
  in .comment?     then io << "<!--n" << index << "-->"
  in .instruction? then io << "<?n" << index << "?>"
  in .attribute?, .namespace?
    # An element writes its attributes, and nothing declares `xml`.
  in .element?, .attributed?
    io << "<n" << index
    model.each_with_index do |entry, place|
      io << " n" << place << "='v'" if whole && entry.parent == index && entry.kind.attribute?
    end
    io << '>'
    write_children(io, model, index, whole)
    io << "</n" << index << '>'
  end
end

private def write_children(io : IO, model : Model, index : UInt8, whole : Bool) : Nil
  model.each_with_index do |entry, child|
    write(io, model, child.to_u8, whole) if entry.parent == index && !entry.beside?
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

# Adds what `write` left out, the last element first, so that storage order is
# not document order.
private def add_by_edits(model : Model, document : Mica::XML::Document) : Nil
  nodes_under(document.node).select(&.element?).reverse_each do |element|
    model.each_with_index do |entry, place|
      next unless entry.parent == place_of(element)
      element["n#{place}"] = "v" if entry.kind.attribute?
      element.content = "n#{place}" if entry.kind.text? && only_child?(model, place.to_u8)
    end
  end
end

# The nodes that `unlink` can cut out of the document, one at a time.
private def cuts(model : Model) : Array(UInt8)
  (1_u8...model.size.to_u8).reject { |place| model[place].kind.namespace? }.to_a
end

# The two texts that the cut at *place* joins, the first one first.
private def joined_texts(model : Model, place : UInt8) : {UInt8, UInt8}?
  return if model[place].beside?
  siblings = (0_u8...model.size.to_u8).select { |other| model[other].parent == model[place].parent && !model[other].beside? }.to_a
  spot = siblings.index!(place)
  return if spot == 0 || spot == siblings.size - 1
  before, after = siblings[spot - 1], siblings[spot + 1]
  {before, after} if model[before].kind.text? && model[after].kind.text?
end

private def form(written : Model, edited : Bool, cut : UInt8?) : Form
  document = Mica::XML.parse(String.build { |io| write(io, written, 0_u8, whole: !edited) })
  add_by_edits(written, document) if edited
  name = "#{edited ? "edited" : "parsed"}, cut #{cut || "nowhere"}: #{written}"
  places = Array(UInt8).new(written.size, &.to_u8)
  return Form.new(name, written, places, nodes_under(document.node)) unless cut
  top = nodes_under(document.node).find! { |node| place_of(node) == cut }
  top.unlink
  model = written.dup
  model[cut] = Entry.new(written[cut].kind, nil)
  inside, outside = places.partition { |place| top_of(model, place) == cut }
  places = outside + inside
  nodes = nodes_under(document.node) + nodes_under(top)
  joined = joined_texts(written, cut)
  return Form.new(name, model, places, nodes) unless joined
  first, second = joined
  spot = places.index!(second)
  places.delete_at(spot)
  Form.new(name, model, places, nodes, nodes.delete_at(spot), first)
end

# Every form of a document: as parsed and with edits, each whole and with every
# node cut out in turn.
private def forms(written : Model) : Array(Form)
  [false, true].flat_map do |edited|
    [form(written, edited, nil)] + cuts(written).map { |cut| form(written, edited, cut) }
  end
end

private def place_of(node : Mica::XML::Node) : UInt8
  return 0_u8 if node.type.document_node?
  if node.type.namespace_decl?
    element = node.parent || raise "A namespace node without an element"
    return place_of(element) + 1_u8
  end
  # XPath gives two joined texts as one, "n3n5": its place is the first one's.
  label(node).split('n')[1].to_u8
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

  it "keeps an unlinked tree in document order after an edit" do
    document = Mica::XML.parse("<b><a/><c/><d/></b>")
    last = document.xpath_nodes("/b/d")[0]
    document.xpath_nodes("/b/a")[0].content = "x"
    document.xpath_nodes("/b")[0].unlink
    last.xpath_nodes("preceding::node()").map { |node| label(node) }.should eq(["a", "x", "c"])
    last.xpath_nodes("(preceding::node())[last()]").map { |node| label(node) }.should eq(["c"])
  end

  it "answers for each tree when the context nodes are in two trees" do
    document = Mica::XML.parse("<r><a/><z/><b><c/><d/></b><e/></r>")
    element = document.xpath_nodes("/r/b")[0]
    element.unlink
    element.xpath_nodes("(d | /r/z)/preceding::node()").map(&.name).should eq(["a", "c"])
    element.xpath_nodes("(c | /r/z)/following::node()").map(&.name).should eq(["e", "d"])
  end

  it "counts two texts that an edit joined as one in a saved node set" do
    ["b", "<![CDATA[b]]>"].each do |second_text|
      document = Mica::XML.parse("<b>a<x/>#{second_text}<z/></b>")
      root = document.xpath_nodes("/b")[0]
      saved = document.xpath("/b/text()[2] | /b/z")
      variables = {"saved" => saved} of String => Mica::XML::XPath::Value
      ["/b/x", "/b/z", "/b"].each { |path| document.xpath_nodes(path)[0].unlink }
      root.xpath("count($saved/preceding::text())", variables: variables).should eq(0.0), second_text
      root.xpath_nodes("$saved/self::text()", variables: variables).map(&.content).should eq(root.xpath_nodes("text()").map(&.content)), second_text
      root.xpath("string($saved[1])", variables: variables).should eq("ab"), second_text
    end
  end

  it "selects nothing before or after an unlinked attribute" do
    document = Mica::XML.parse("<r><a/><b c='1'/><d/></r>")
    attribute = document.xpath_nodes("/r/b/@c")[0]
    attribute.unlink
    attribute.xpath_nodes("preceding::node()").size.should eq(0_u8)
    attribute.xpath_nodes("following::node()").size.should eq(0_u8)
  end

  it_satisfies "XPATH10-2.2-axes", "agrees with section 2.2 from every node of every small document" do
    from_one = 0_u32
    from_two = 0_u32
    partitions = 0_u32
    list_of_forms = 0_u32
    list_of_models = models(4_u8)
    single = AXES.map { |axis| Mica::XML::XPath.compile("#{axis}::node()") }
    double = AXES.map { |axis| Mica::XML::XPath.compile("$two/#{axis}::node()") }
    list_of_models.each do |written|
      forms(written).each do |form|
        list_of_forms += 1_u32
        model, places, nodes = form.model, form.places, form.nodes
        nodes.map { |node| place_of(node) }.should eq(places), form.name
        # What each axis holds from each node, by the definition.
        contexts = form.contexts
        expected = contexts.map do |context, _|
          AXES.map { |axis| places.select { |place| on_axis?(model, axis, context, place) } }
        end
        contexts.each_with_index do |(context, node), index|
          results = single.map { |expression| places_of(expression.evaluate(node)) }
          from_one += results.size
          results.should eq(expected[index]), "from n#{context}, #{form.name}"
          next if model[context].beside?
          parts = %w[ancestor descendant following preceding self].flat_map { |axis| results[AXES.index!(axis)] }
          tree = places.select { |place| top_of(model, place) == top_of(model, context) && !model[place].beside? }
          parts.sort.should eq(tree), "the parts from n#{context}, #{form.name}"
          partitions += 1_u32
        end
        # Two nodes at once take another way through the code.
        next if form.held.nil? && written.count { |entry| !entry.beside? } > 4
        contexts.each_with_index do |(_, first), left|
          (left + 1...contexts.size).each do |right|
            two = {"two" => Mica::XML::NodeSet.new([contexts[right][1], first])} of String => Mica::XML::XPath::Value
            double.each_with_index do |expression, axis|
              from_two += 1_u32
              union = places.select { |place| expected[left][axis].includes?(place) || expected[right][axis].includes?(place) }
              places_of(expression.evaluate(first, variables: two)).should eq(union), "#{AXES[axis]} from n#{contexts[left][0]} and n#{contexts[right][0]}, #{form.name}"
            end
          end
        end
      end
    end
    {list_of_models.size, list_of_forms, from_one, from_two, partitions}.should eq({1_176, 16_428_u32, 2_074_696_u32, 577_902_u32, 80_312_u32})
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

      # The contexts are d, in the unlinked tree, and a, in the document. The
      # first evaluation also reads the order of the 6 nodes, 24 operations.
      it_satisfies "MICA-LIMITS", "climbs from each context node to the top of its tree" do
        expression = Mica::XML::XPath.compile(FROM_TWO_TREES)
        node = last_node_of_unlinked_tree
        [127_u8, 103_u8].each do |cost|
          expression.evaluate(node, budget: limit(cost)).as(Mica::XML::NodeSet).map(&.name).should eq(["c"])
        end
      end

      # The first evaluation also reads the order of the 7 nodes, 28 operations.
      it_satisfies "MICA-LIMITS", "climbs each parent link once and walks one tree once" do
        expression = Mica::XML::XPath.compile(FROM_ONE_TREE)
        node = last_node_of_deeper_unlinked_tree
        [51_u8, 23_u8].each do |cost|
          expression.evaluate(node, budget: limit(cost)).as(Mica::XML::NodeSet).map(&.name).should eq(["d"])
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

      it_satisfies "MICA-LIMITS", "stops the climb in a second tree" do
        error = expect_raises(Mica::WorkBudgetExceededError, %((allowance 126) in XPath "#{FROM_TWO_TREES}")) do
          Mica::XML::XPath.compile(FROM_TWO_TREES).evaluate(last_node_of_unlinked_tree, budget: limit(126_u8))
        end
        error.allowance.should eq(126_u8)
      end

      it_satisfies "MICA-LIMITS", "stops the walk in one unlinked tree" do
        error = expect_raises(Mica::WorkBudgetExceededError, %((allowance 50) in XPath "#{FROM_ONE_TREE}")) do
          Mica::XML::XPath.compile(FROM_ONE_TREE).evaluate(last_node_of_deeper_unlinked_tree, budget: limit(50_u8))
        end
        error.allowance.should eq(50_u8)
      end
    end
  end
end
