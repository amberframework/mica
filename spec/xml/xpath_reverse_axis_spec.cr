require "../spec_helper"

# The axes of the walks. The namespace axis has an example of its own.
private AXES = %w[
  ancestor ancestor-or-self attribute child descendant descendant-or-self
  following following-sibling parent preceding preceding-sibling self
]

# XPath 1.0 section 2.4: "The ancestor, ancestor-or-self, preceding, and
# preceding-sibling axes are reverse axes; all other axes are forward axes."
private REVERSE_AXES = %w[ancestor ancestor-or-self preceding preceding-sibling]

private MIXED = %(<r x="1"><e>t<!--c--><e y="2"/></e><?p d?>u<![CDATA[v]]><f><e/><e/></f></r>)

# One node of a tree: its parent's place in document order (nil for the root).
private record Place, node : Mica::XML::Node, parent : UInt8?, attribute : Bool

# A predicate as it is written, and its meaning for a node from its position,
# the number of nodes and the node.
private record Predicate, text : String, keeps : Proc(UInt8, UInt8, Place, Bool)

# The nodes of a document in document order, read through `Node`. The
# methods answer from the text of XPath 1.0 sections 2.2 and 2.4 alone.
private class Tree
  getter list_of_places = [] of Place

  def initialize(document : Mica::XML::Document)
    add(document.node, nil)
    @numbers = {} of Mica::XML::Node => UInt8
    @list_of_places.each_with_index { |place, number| @numbers[place.node] = number.to_u8 }
  end

  def size : UInt8
    @list_of_places.size.to_u8
  end

  def numbers(nodes : Mica::XML::NodeSet) : Array(UInt8)
    nodes.map { |node| @numbers[node] }.to_a
  end

  # The nodes of *axis* in document order (section 2.2).
  def axis(context : UInt8, axis : String) : Array(UInt8)
    (0_u8...size).select { |number| on_axis?(number, context, axis) }.to_a
  end

  # The nodes that `axis::node()` and the predicates select, in document order.
  # Each predicate numbers what the one before it kept, from 1, in the order of
  # the axis: nearest first for a reverse axis (section 2.4).
  def step(context : UInt8, axis : String, list_of_predicates : Array(Predicate)) : Array(UInt8)
    nodes = axis(context, axis)
    nodes.reverse! if REVERSE_AXES.includes?(axis)
    list_of_predicates.each { |predicate| nodes = filter(nodes, predicate) }
    nodes.sort
  end

  def filter(nodes : Array(UInt8), predicate : Predicate) : Array(UInt8)
    position = 0_u8
    nodes.select do |number|
      position += 1
      predicate.keeps.call(position, nodes.size.to_u8, @list_of_places[number])
    end
  end

  private def add(node : Mica::XML::Node, parent : UInt8?, attribute : Bool = false) : Nil
    number = size
    @list_of_places << Place.new(node, parent, attribute)
    node.attributes.each { |child| add(child, number, attribute: true) } if node.element?
    return if attribute
    after_text = false
    node.children.each do |child|
      character_data = child.text? || child.cdata?
      # Section 5.7: a text node never has a sibling that is a text node.
      add(child, number) unless character_data && after_text
      after_text = character_data
    end
  end

  private def inside?(number : UInt8, ancestor : UInt8) : Bool
    parent = @list_of_places[number].parent
    while parent
      return true if parent == ancestor
      parent = @list_of_places[parent].parent
    end
    false
  end

  private def on_axis?(number : UInt8, context : UInt8, axis : String) : Bool
    place = @list_of_places[number]
    from = @list_of_places[context]
    case axis
    when "self"               then number == context
    when "parent"             then number == from.parent
    when "ancestor"           then inside?(context, number)
    when "ancestor-or-self"   then number == context || inside?(context, number)
    when "attribute"          then place.attribute && place.parent == context
    when "descendant-or-self" then number == context || (!place.attribute && inside?(number, context))
    when "child"              then !place.attribute && place.parent == context
    when "descendant"         then !place.attribute && inside?(number, context)
    when "following"          then !place.attribute && number > context && !inside?(number, context)
    when "preceding"          then !place.attribute && number < context && !inside?(context, number)
    when "following-sibling"  then sibling?(place, from) && number > context
    when "preceding-sibling"  then sibling?(place, from) && number < context
    else                           raise ArgumentError.new("Unknown axis #{axis}")
    end
  end

  private def sibling?(place : Place, from : Place) : Bool
    !place.attribute && !from.attribute && place.parent == from.parent
  end
end

private def trees : Array(Tree)
  edited = Mica::XML.parse(MIXED)
  # New text nodes are stored behind all others, so the order of storage is
  # not document order in this tree.
  edited.xpath_nodes("//f/e").each(&.content=("new"))
  [
    Mica::XML.parse(%(<r><e k="a"><e/></e><e k="b"/><f/><e k="c"/></r>)),
    Mica::XML.parse(%(<r><e><f><e i="1" j="2"><e/><f/></e></f></e></r>)),
    Mica::XML.parse(MIXED),
    edited,
  ].map { |document| Tree.new(document) }
end

private def at(number : UInt8) : Predicate
  Predicate.new("[#{number}]", ->(position : UInt8, _last : UInt8, _place : Place) { position == number })
end

private def past(number : UInt8) : Predicate
  Predicate.new("[position() > #{number}]", ->(position : UInt8, _last : UInt8, _place : Place) { position > number })
end

private def from_last(number : UInt8) : Predicate
  Predicate.new("[last() - #{number}]", ->(position : UInt8, last : UInt8, _place : Place) { position + number == last })
end

# Every form of predicate at each position from one below the first to one
# past the last of *count* nodes, and one that reads no position.
private def predicates(count : UInt8) : Array(Predicate)
  by_name = Predicate.new("[self::e]", ->(_position : UInt8, _last : UInt8, place : Place) { place.node.element? && place.node.name == "e" })
  [by_name] + (0_u8..count + 1).flat_map { |number| [at(number), past(number), from_last(number)] }
end

# The axes that the walks compare for *context*. `preceding` from the document
# node (0) is left out: which nodes it holds is a question of its own, and
# this file is about the order in which an axis is counted.
private def axes(context : UInt8) : Array(String)
  context == 0 ? AXES - ["preceding"] : AXES
end

private def siblings : Mica::XML::Document
  Mica::XML.parse(%(<r><e k="a"/><e k="b"/><e k="c"/><f/></r>))
end

private def keys(path : String) : Array(String)
  siblings.xpath_nodes("#{path}/@k").map(&.content).to_a
end

# An expression over 101 children, its exact cost in operations and the number
# of nodes it selects. The steps use `*`: finding a name costs more in a
# process whose hash seed makes names collide.
private COSTS = [
  {"/*/*", 209_u16, 101_u8},
  {"/*/*[last()]/preceding-sibling::*[1]", 615_u16, 1_u8},
]

private def limit(operations : UInt16) : Mica::Core::WorkBudget
  Mica::Core::WorkBudget.new(operations_per_unit: 0, base_operations: operations)
end

private def many_children : Mica::XML::Document
  Mica::XML.parse("<r>#{"<e/>" * 100}<f/></r>")
end

describe "Mica::XML::XPath positions in a step" do
  # The answers are those of the sentences in XPath 1.0 section 2:
  # "preceding-sibling::chapter[position()=1] selects the previous chapter
  # sibling of the context node", and the note in section 3.3: "(preceding::foo)[1]
  # returns the first foo element in document order", while "preceding::foo[1]
  # returns the first foo element in reverse document order".
  it_satisfies "XPATH10-2.4-predicates", "counts from the nearest node on a reverse axis" do
    keys("/r/f/preceding-sibling::e[position()=1]").should eq ["c"]
    keys("/r/f/preceding::e[1]").should eq ["c"]
    keys("(/r/f/preceding::e)[1]").should eq ["a"]
    siblings.xpath("name(/r/f/ancestor::*[1])").should eq "r"
    siblings.xpath("name(/r/f/ancestor-or-self::*[1])").should eq "f"
    siblings.xpath("count(//f[preceding-sibling::e[1]/@k = 'c'])").should eq 1.0
  end

  context "at the boundary: the first and the last position" do
    it_satisfies "XPATH10-2.4-predicates", "selects the nearest and the farthest node" do
      keys("/r/f/preceding-sibling::e[1]").should eq ["c"]
      keys("/r/f/preceding-sibling::e[3]").should eq ["a"]
      keys("/r/f/preceding-sibling::e[last()]").should eq ["a"]
    end
  end

  context "just past the boundary: position 0 and one past the last" do
    it_satisfies "XPATH10-2.4-predicates", "selects nothing" do
      keys("/r/f/preceding-sibling::e[0]").should be_empty
      keys("/r/f/preceding-sibling::e[4]").should be_empty
      keys("/r/f/preceding-sibling::e[last() + 1]").should be_empty
    end
  end

  it_satisfies "XPATH10-2.4-predicates", "returns the nodes of a step in document order" do
    keys("/r/f/preceding-sibling::e[position() < 3]").should eq ["b", "c"]
    keys("/r/f/preceding-sibling::e[position() > 1][1]").should eq ["b"]
  end

  # The walks below read their nodes through `Node#children` and
  # `Node#attributes`, which hold no namespace node. Section 5.4 puts the
  # namespace nodes behind their element, so `a` precedes the context, and
  # the namespace axis is a forward one.
  it_satisfies "XPATH10-2.4-predicates", "counts from the nearest node when the step starts from a namespace node, and forward on its axis" do
    document = Mica::XML.parse(%(<r><a/><b/><c xmlns:p="u" xmlns:q="v"/></r>))
    from_p = "/r/c/namespace::p"
    document.xpath("name(#{from_p}/ancestor::*[1])").should eq "c"
    document.xpath("name(#{from_p}/ancestor::*[last()])").should eq "r"
    document.xpath("name(#{from_p}/preceding::*[1])").should eq "b"
    document.xpath("name(#{from_p}/preceding::*[2])").should eq "a"
    document.xpath("count(#{from_p}/preceding::*[3])").should eq 0.0
    list = document.xpath_nodes("/r/c/namespace::*").map(&.name).to_a
    list.size.should eq 3
    list.each_with_index(1) do |name, position|
      document.xpath("name(/r/c/namespace::*[#{position}])").should eq name
    end
    document.xpath("count(/r/c/namespace::*[4])").should eq 0.0
  end

  # A step along a forward axis from one node is in order already, and a reverse
  # step sorts only the nodes that its predicates keep.
  context "at the boundary: a work budget of exactly the cost" do
    it_satisfies "MICA-LIMITS", "evaluates the expression" do
      COSTS.each do |path, cost, count|
        nodes = Mica::XML::XPath.compile(path).evaluate(many_children.node, budget: limit(cost)).as(Mica::XML::NodeSet)
        nodes.size.should eq(count), path
      end
    end
  end

  context "just past the boundary: a work budget one operation below the cost" do
    it_satisfies "MICA-LIMITS", "stops the evaluation" do
      COSTS.each do |path, cost, _|
        expect_raises(Mica::WorkBudgetExceededError, %((allowance #{cost - 1}) in XPath "#{path}")) do
          Mica::XML::XPath.compile(path).evaluate(many_children.node, budget: limit(cost - 1_u16))
        end
      end
    end
  end

  it_satisfies "XPATH10-2.4-predicates", "agrees with the definition for one or two predicates on every axis from every node" do
    checked = 0_u32
    trees.each do |tree|
      tree.list_of_places.each_with_index do |place, context|
        axes(context.to_u8).each do |axis|
          nodes = tree.axis(context.to_u8, axis)
          tree.numbers(place.node.xpath_nodes("#{axis}::node()")).should eq(nodes), "#{axis}::node() from node #{context}"
          predicates(nodes.size.to_u8).each do |first|
            kept = tree.step(context.to_u8, axis, [first])
            path = "#{axis}::node()#{first.text}"
            tree.numbers(place.node.xpath_nodes(path)).should eq(kept), "#{path} from node #{context}"
            predicates(kept.size.to_u8).each do |second|
              expected = tree.step(context.to_u8, axis, [first, second])
              both = path + second.text
              tree.numbers(place.node.xpath_nodes(both)).should eq(expected), "#{both} from node #{context}"
              checked += 1
            end
          end
        end
      end
    end
    checked.should eq 60_917_u32
  end

  it_satisfies "XPATH10-3.3-node-sets", "counts a parenthesized step in document order, on every axis from every node" do
    checked = 0_u32
    trees.each do |tree|
      tree.list_of_places.each_with_index do |place, context|
        axes(context.to_u8).each do |axis|
          predicates(tree.axis(context.to_u8, axis).size.to_u8).each do |first|
            kept = tree.step(context.to_u8, axis, [first])
            predicates(kept.size.to_u8).each do |second|
              path = "(#{axis}::node()#{first.text})#{second.text}"
              tree.numbers(place.node.xpath_nodes(path)).should eq(tree.filter(kept, second)), "#{path} from node #{context}"
              checked += 1
            end
          end
        end
      end
    end
    checked.should eq 60_917_u32
  end

  it_satisfies "XPATH10-2.4-predicates", "counts for each of two context nodes by itself and joins the results without repeats" do
    checked = 0_u32
    trees.each do |tree|
      (0_u8...tree.size).to_a.each_combination(2) do |pair|
        # The later node comes first: the evaluator has to order the contexts.
        contexts = Mica::XML::NodeSet.new(pair.reverse.map { |number| tree.list_of_places[number].node })
        variables = {"n" => contexts} of String => Mica::XML::XPath::Value
        axes(pair[0]).each do |axis|
          predicates(pair.max_of { |context| tree.axis(context, axis).size.to_u8 }).each do |predicate|
            [[predicate], [predicate, at(1)], [past(1), predicate]].each do |list|
              expected = pair.flat_map { |context| tree.step(context, axis, list) }.uniq!.sort!
              path = "$n/#{axis}::node()#{list.join(&.text)}"
              found = contexts[0].xpath_nodes(path, variables: variables)
              tree.numbers(found).should eq(expected), "#{path} from nodes #{pair}"
              checked += 1
            end
          end
        end
      end
    end
    checked.should eq 134_394_u32
  end
end
