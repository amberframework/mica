module Mica::XML::XPath
  # :nodoc:
  #
  # Evaluates a parsed expression against one document. Node sets are
  # arrays of arena indices kept in document order. A namespace node has no
  # place in the arena: it is a negative number that names an entry of
  # `@list_of_namespace_nodes` (see `namespace_node`).
  #
  # Every node visit, predicate evaluation, sort and string byte is charged
  # to a `Core::WorkMeter`. Axis steps whose predicates ignore the proximity
  # position are evaluated once over the union of their contexts, so each
  # such step is linear in the document size plus its result; positional
  # steps are evaluated per context, as XPath requires, and are bounded by
  # the budget.
  class Evaluator
    alias Result = Array(Int32) | String | Float64 | Bool

    # Resolved form of a node test.
    private record Matcher, kind : TestKind, local_id : Int32, uri_id : Int32, target : String?

    # The namespace node that *declaration* (an index, or
    # `Document::XML_DECLARATION`) gives the element *owner*.
    private record NamespaceNode, owner : UInt32, declaration : Int32

    # The number of the first namespace node; the next ones count down. -1
    # stays free for "no node".
    private FIRST_NAMESPACE_NODE = -2

    @names : NameTable
    @offset = 0
    # Unique ID => element, read from the document at the first id() call.
    @elements_by_id : Hash(String, UInt32)?
    # The namespace nodes met so far, those of one element side by side.
    @list_of_namespace_nodes = [] of NamespaceNode
    # Element => its namespace nodes, first and last, filled at the first visit.
    @namespace_nodes_by_element = {} of UInt32 => {Int32, Int32}

    # Without *namespaces*, the prefixes declared on the document element
    # are used; collecting them is charged to *meter*.
    def initialize(@document : Document, namespaces : Hash(String, String)?, @variables : Hash(String, Value)?,
                   @meter : Core::WorkMeter, @source : String)
      @names = @document.names
      @namespace_aware = @document.namespace_aware?
      @namespaces = namespaces || {} of String => String
      # A spent or expired meter stops before any work.
      work_limit_reached
      collect_root_namespaces unless namespaces
    end

    # Reads the namespace declarations of the document element into
    # `@namespaces`, charging each node visited and each URI byte copied
    # before the copy.
    private def collect_root_namespaces : Nil
      child = @document.data(0).first_child
      while child >= 0
        charge(1)
        break if @document.kind(child).element_node?
        child = @document.data(child).next_sibling
      end
      return if child < 0
      attribute = @document.data(child).first_attribute
      while attribute >= 0
        record = @document.data(attribute)
        charge(1)
        if record.kind.namespace_decl?
          value = @document.value_bytes(attribute)
          charge(value.size)
          prefix_id = @document.declared_prefix_id(record.name_id)
          prefix = prefix_id == NameTable::EMPTY_ID ? "xmlns" : @names[prefix_id]
          # The prefix is hashed into the table.
          charge(prefix.bytesize)
          @namespaces[prefix] = String.new(value)
        end
        attribute = record.next_sibling
      end
    end

    def run(expression : Expr, context : Node) : Value
      checked { to_value(evaluate(expression, text_run_start(number_of(context)), 1, 1)) }
    end

    # Evaluates and converts with `string()`, charging the conversion.
    def run_string(expression : Expr, context : Node) : String
      checked { to_string(evaluate(expression, text_run_start(number_of(context)), 1, 1)) }
    end

    # Evaluates and converts with `number()`, charging the conversion.
    def run_number(expression : Expr, context : Node) : Float64
      checked { to_number(evaluate(expression, text_run_start(number_of(context)), 1, 1)) }
    end

    # Evaluates and converts with `boolean()`.
    def run_boolean(expression : Expr, context : Node) : Bool
      checked { to_boolean(evaluate(expression, text_run_start(number_of(context)), 1, 1)) }
    end

    # Checks the budget and the deadline before the evaluation starts and
    # again before its result is returned, so a short evaluation on a spent
    # or expired meter never succeeds between clock checkpoints.
    private def checked(&)
      work_limit_reached
      result = yield
      work_limit_reached
      result
    end

    # Charges *count* operations and raises when the budget or the deadline
    # trips. The error's position is the expression being evaluated.
    @[AlwaysInline]
    private def charge(count : Int) : Nil
      work_limit_reached if @meter.charge(count)
    end

    private def work_limit_reached : Nil
      verdict = @meter.verdict
      return if verdict.within?
      @meter.raise_exceeded(verdict, expression_position, expression_context)
    end

    # The expression, quoted (at most `XPath::EXCERPT_CHARS` characters),
    # for budget messages.
    private def expression_context : String
      "in XPath #{XPath.quote(@source)}"
    end

    # The position of the expression part being evaluated: line 1, the
    # column in characters and the byte offset.
    private def expression_position : Core::Position
      XPath.expression_position(@source, @offset)
    end

    # XPath sees a run of adjacent text and CDATA siblings as one node, so a
    # context inside a run is moved to the run's first node.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def text_run_start(node : Int32) : Int32
      current = node
      while text_continuation?(current, kind_of(current))
        charge(1)
        current = @document.data(current).previous_sibling
      end
      current
    end

    # Returns what `text_run_start` returns, for the nodes of a saved set.
    # *run_starts* keeps the answer for each text on the way, so the steps of a
    # run are taken once however many of its texts are in the set.
    # collar: none, an internal class: spec/xml/xpath_axes_spec.cr tests what calls it
    private def saved_text_run_start(node : Int32, run_starts : Hash(Int32, Int32)) : Int32
      passed = [] of Int32
      current = node
      until run_starts.has_key?(current) || !text_continuation?(current, kind_of(current))
        charge(1)
        passed << current
        current = @document.data(current).previous_sibling
      end
      run_start = run_starts[current]? || current
      passed.each { |text| run_starts[text] = run_start }
      run_start
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def to_value(result : Result) : Value
      if result.is_a?(Array(Int32))
        charge(result.size)
        NodeSet.new(result.map { |node| public_node(node) })
      else
        result
      end
    end

    def evaluate(expression : Expr, node : Int32, position : Int32, size : Int32) : Result
      @offset = expression.offset
      charge(1)
      if expression.is_a?(PathExpr)
        evaluate_path(expression, node, position, size)
      elsif expression.is_a?(BinaryExpr)
        evaluate_binary(expression, node, position, size)
      elsif expression.is_a?(FunctionCall)
        call_function(expression, node, position, size)
      elsif expression.is_a?(LiteralExpr)
        expression.value
      elsif expression.is_a?(NumberExpr)
        expression.value
      elsif expression.is_a?(NegateExpr)
        -to_number(evaluate(expression.operand, node, position, size))
      elsif expression.is_a?(FilterExpr)
        evaluate_filter(expression, node, position, size)
      elsif expression.is_a?(VariableExpr)
        variable(expression.name)
      else
        raise XPathError.new("Unsupported expression #{expression.class}")
      end
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def variable(name : String) : Result
      # The name is hashed for the lookup.
      charge(name.bytesize + 1)
      value = @variables.try(&.[name]?)
      raise XPathError.new("Undefined XPath variable $#{XPath.excerpt(name)}") if value.nil?
      if value.is_a?(NodeSet)
        charge(value.size)
        run_starts = {} of Int32 => Int32
        nodes = value.map do |node|
          unless node.document.same?(@document)
            raise XPathError.new("Variable $#{XPath.excerpt(name)} holds nodes from another document")
          end
          # An edit since the set was made can have joined this text to the one before it.
          saved_text_run_start(number_of(node), run_starts)
        end
        sort_unique(nodes)
      else
        charge(value.bytesize) if value.is_a?(String)
        value
      end
    end

    # --- Namespace nodes ------------------------------------------------------

    private def namespace_node(node : Int32) : NamespaceNode
      @list_of_namespace_nodes[FIRST_NAMESPACE_NODE - node]
    end

    private def namespace_node?(node : Int32) : Bool
      node <= FIRST_NAMESPACE_NODE
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def kind_of(node : Int32) : Node::Type
      namespace_node?(node) ? Node::Type::NAMESPACE_DECL : @document.kind(node)
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def parent_of(node : Int32) : Int32
      namespace_node?(node) ? namespace_node(node).owner.to_i32 : @document.data(node).parent
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def public_node(node : Int32) : Node
      return Node.new(@document, node) unless namespace_node?(node)
      entry = namespace_node(node)
      Node.new(@document, entry.declaration, entry.owner.to_i32)
    end

    # Returns the number that stands for *node* in this evaluation.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def number_of(node : Node) : Int32
      return node.index if node.owner < 0
      each_namespace_node(node.owner) do |candidate|
        return candidate if namespace_node(candidate).declaration == node.index
      end
      # An edit took the declaration away or put another one before it.
      raise XPathError.new("The namespace node #{XPath.quote(node.name)} is no longer in scope on its element")
    end

    # Yields the namespace nodes of the element *node*, charging each.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def each_namespace_node(node : Int32, & : Int32 ->) : Nil
      return unless @namespace_aware && kind_of(node).element_node?
      number, last = @namespace_nodes_by_element[node.to_u32] ||= collect_namespace_nodes(node.to_u32)
      while number >= last
        charge(1)
        yield number
        number -= 1
      end
    end

    # Adds one namespace node per namespace in scope on *element* (XPath 1.0
    # section 5.4) and returns the first and the last. `xml` comes first and
    # is never redeclared. Then the declarations count from the element
    # outward: the nearest one of a prefix decides, and one with an empty URI
    # takes the prefix out of scope.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def collect_namespace_nodes(element : UInt32) : {Int32, Int32}
      first = FIRST_NAMESPACE_NODE - @list_of_namespace_nodes.size
      @list_of_namespace_nodes << NamespaceNode.new(element, Document::XML_DECLARATION)
      decided_prefixes = Set{@document.bound_prefix_id(Document::XML_DECLARATION)}
      current = element.to_i32
      while current >= 0
        charge(1)
        record = @document.data(current)
        attribute = record.first_attribute
        while attribute >= 0
          charge(1)
          declaration = @document.data(attribute)
          if declaration.kind.namespace_decl? && decided_prefixes.add?(@document.bound_prefix_id(attribute))
            @list_of_namespace_nodes << NamespaceNode.new(element, attribute) unless @document.value_bytes(attribute).empty?
          end
          attribute = declaration.next_sibling
        end
        current = record.parent
      end
      {first, FIRST_NAMESPACE_NODE + 1 - @list_of_namespace_nodes.size}
    end

    # --- Paths ----------------------------------------------------------------

    private def evaluate_path(path : PathExpr, node : Int32, position : Int32, size : Int32) : Result
      nodes = if filter = path.filter
                node_set(evaluate(filter, node, position, size), "a path step")
              elsif path.absolute?
                [0]
              else
                [node]
              end
      steps = path.list_of_steps
      index = 0
      while index < steps.size
        step = steps[index]
        @offset = step.offset
        # Each step costs at least one operation, also on an empty set.
        charge(1)
        following = steps[index + 1]?
        if following && step.descendant_or_self_node? && following.axis.child? && following.position_free?
          # The pair is two steps: the second is charged here.
          charge(1)
          # `//name[pred]` equals `descendant::name[pred]` when the
          # predicates ignore proximity position: one scan instead of a
          # child step per descendant.
          nodes = apply_step(nodes, Axis::Descendant, following.test, following.list_of_predicates, true)
          index += 2
        else
          nodes = apply_step(nodes, step.axis, step.test, step.list_of_predicates, step.position_free?)
          index += 1
        end
      end
      nodes
    end

    private def evaluate_filter(filter : FilterExpr, node : Int32, position : Int32, size : Int32) : Result
      nodes = node_set(evaluate(filter.primary, node, position, size), "a predicate")
      filter.list_of_predicates.each do |predicate|
        charge(1)
        nodes = apply_predicate(nodes, predicate)
      end
      nodes
    end

    private def node_set(result : Result, context : String) : Array(Int32)
      return result if result.is_a?(Array(Int32))
      raise XPathError.new("Expected a node set before #{context}, got #{result.class}")
    end

    # *contexts* are in document order. When the step's predicates ignore
    # the proximity position, the step runs once over the union of the
    # contexts' axes (each node visited once); otherwise it runs per
    # context, as the predicates' positions depend on it.
    # collar: none, an internal class: spec/xml/xpath_reverse_axis_spec.cr tests what calls it
    private def apply_step(contexts : Array(Int32), axis : Axis, test : NodeTest, predicates : Array(Expr), position_free : Bool) : Array(Int32)
      # Every context is inspected at least once, whatever the axis yields.
      charge(contexts.size)
      matcher = resolve(test)
      order = StepOrder.for(axis, contexts.size > 1, position_free)
      if position_free || contexts.size <= 1
        result = [] of Int32
        each_axis_node_of_all(contexts, axis) do |candidate|
          result << candidate if matches?(candidate, axis, matcher)
        end
        result = sort_unique(result) if order.sort_before_predicates?
        predicates.each { |predicate| result = apply_predicate(result, predicate) }
      else
        result = [] of Int32
        candidates = [] of Int32
        contexts.each do |context|
          candidates.clear
          each_axis_node(context, axis) { |candidate| candidates << candidate if matches?(candidate, axis, matcher) }
          selected = candidates
          predicates.each { |predicate| selected = apply_predicate(selected, predicate) }
          # Copying the selected nodes into the result: charged first.
          charge(selected.size)
          result.concat(selected)
        end
      end
      order.sort_after_predicates? ? sort_unique(result) : result
    end

    # Evaluates *predicate* for each node. *nodes* are in axis order when a
    # predicate of the step may depend on the proximity position, and otherwise
    # in document order, also for a parenthesized expression.
    private def apply_predicate(nodes : Array(Int32), predicate : Expr) : Array(Int32)
      size = nodes.size
      # One evaluation per node, also when the predicate is constant.
      charge(size + 1)
      selected = [] of Int32
      nodes.each_with_index do |node, offset|
        value = evaluate(predicate, node, offset + 1, size)
        keep = value.is_a?(Float64) ? value == offset + 1 : to_boolean(value)
        selected << node if keep
      end
      selected
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def sort_unique(nodes : Array(Int32)) : Array(Int32)
      return nodes if nodes.size < 2
      return sort_with_namespace_nodes(nodes) if includes_namespace_node?(nodes)
      if @document.index_order?
        # Often already in order (a child step over contexts in document
        # order): one pass checks, and the sort is skipped.
        charge(nodes.size)
        return nodes if strictly_increasing?(nodes)
      end
      # Comparison sort: n log2 n comparisons, then one deduplication pass.
      charge(nodes.size.to_i64 * (65 - nodes.size.leading_zeros_count))
      if @document.index_order?
        nodes.sort!
      else
        charge(ORDER_KEY_PASSES * @document.node_count) unless @document.order_keys_ready?
        # sort_by! builds a key per node first.
        charge(nodes.size)
        nodes.sort_by! { |node| @document.order_key(node) }
      end
      drop_adjacent_duplicates(nodes)
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def includes_namespace_node?(nodes : Array(Int32)) : Bool
      return false if @list_of_namespace_nodes.empty?
      charge(nodes.size)
      nodes.any? { |node| namespace_node?(node) }
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def sort_with_namespace_nodes(nodes : Array(Int32)) : Array(Int32)
      charge(ORDER_KEY_PASSES * @document.node_count) unless @document.order_keys_ready?
      # A key per node, then the comparison sort (see `sort_unique`).
      charge(nodes.size.to_i64 * (66 - nodes.size.leading_zeros_count))
      nodes.sort_by! { |node| position_key(node) }
      drop_adjacent_duplicates(nodes)
    end

    # Returns a key that places the namespace nodes of an element after the
    # element and before its attributes (XPath 1.0 section 5).
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def position_key(node : Int32) : UInt64
      return @document.order_key(node).to_u64 << 32 unless namespace_node?(node)
      (@document.order_key(parent_of(node)).to_u64 << 32) + (FIRST_NAMESPACE_NODE - node + 1)
    end

    private def strictly_increasing?(nodes : Array(Int32)) : Bool
      index = 1
      while index < nodes.size
        return false unless nodes[index - 1] < nodes[index]
        index += 1
      end
      true
    end

    # Removes repeats from sorted *nodes* in place (no hashing).
    private def drop_adjacent_duplicates(nodes : Array(Int32)) : Array(Int32)
      kept = 0
      nodes.each_with_index do |node, index|
        next if index > 0 && node == nodes[kept - 1]
        nodes[kept] = node
        kept += 1
      end
      nodes.truncate(0, kept)
    end

    private def resolve(test : NodeTest) : Matcher
      local_id = -1
      uri_id = NameTable::EMPTY_ID
      # Hashing and comparing names is charged before it happens (the bytes
      # hashed and one compare each); probes beyond that are charged after.
      prepaid = 0_i64
      uri = nil
      local = test.local
      prefix = test.prefix
      if prefix && local && !@namespace_aware
        # Without namespace processing `p:a` is one name, matched whole.
        charge(prefix.bytesize.to_i64 + local.bytesize + 1)
        local = "#{prefix}:#{local}"
        prefix = nil
      end
      if prefix
        charge(prefix.bytesize + 1)
        uri = @namespaces[prefix]? || raise XPathError.new("Undefined namespace prefix '#{XPath.excerpt(prefix)}'")
        prepaid += 2_i64 * uri.bytesize + 2
      end
      # The local name, or a processing-instruction target, becomes a name
      # id here, so matching compares ids.
      prepaid += 2_i64 * local.bytesize + 2 if local
      charge(prepaid)
      name_operations = @names.lookup_operations
      local_id = @names.lookup(local.to_slice) if local
      if uri
        uri_id = @names.lookup(uri.to_slice)
        uri_id = -2 if uri_id < 0
      end
      charge(Math.max(@names.lookup_operations - name_operations - prepaid, 0_i64))
      Matcher.new(test.kind, local_id, uri_id, test.kind.pi? ? test.local : nil)
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def matches?(node : Int32, axis : Axis, matcher : Matcher) : Bool
      kind = kind_of(node)
      # XPath sees a run of adjacent text and CDATA nodes as one text node,
      # represented here by the first node of the run. Only the tests that
      # accept text nodes need the check.
      case matcher.kind
      when .any_node?
        !text_continuation?(node, kind)
      when .text?
        (kind.text_node? || kind.cdata_section_node?) && !text_continuation?(node, kind)
      when .comment?
        kind.comment_node?
      when .pi?
        return false unless kind.pi_node?
        matcher.target.nil? || @document.data(node).name_id == matcher.local_id
      else
        return matches_prefix?(node, matcher) if axis.namespace?
        principal = axis.attribute? ? kind.attribute_node? : kind.element_node?
        return false unless principal
        record = @document.data(node)
        case matcher.kind
        when .any_name?
          true
        when .namespace_any?
          record.namespace_uri_id == matcher.uri_id
        else
          # Without namespace processing a name is one unit ("p:a" is not
          # an "a"), so the test compares whole names and never splits one.
          name_id = @namespace_aware ? @document.split_local_id(record.name_id) : record.name_id
          record.namespace_uri_id == matcher.uri_id && name_id == matcher.local_id
        end
      end
    end

    # A namespace node is named by its prefix and is in no namespace itself.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def matches_prefix?(node : Int32, matcher : Matcher) : Bool
      return true if matcher.kind.any_name?
      return false if matcher.uri_id != NameTable::EMPTY_ID
      matcher.kind.namespace_any? || @document.bound_prefix_id(namespace_node(node).declaration) == matcher.local_id
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def attribute_like?(node : Int32) : Bool
      kind = kind_of(node)
      kind.attribute_node? || kind.namespace_decl?
    end

    # Yields every node on *axis* from any of *contexts* (in document
    # order), each at most once, visiting O(document + result) nodes.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def each_axis_node_of_all(contexts : Array(Int32), axis : Axis, & : Int32 ->) : Nil
      if contexts.size == 1
        each_axis_node(contexts[0], axis) { |node| yield node }
        return
      end
      case axis
      when .child?, .attribute?, .namespace?, .self?
        # Disjoint for distinct contexts.
        contexts.each { |context| each_axis_node(context, axis) { |node| yield node } }
      when .descendant?, .descendant_or_self?
        covered_until = -1
        visited = Set(Int32).new
        contexts.each do |context|
          if @document.index_order?
            # A context inside an earlier context's subtree adds nothing.
            next if context < covered_until && !attribute_like?(context)
            covered_until = Math.max(covered_until, @document.subtree_end(context) { charge(1) }) unless attribute_like?(context)
            each_axis_node(context, axis) { |node| yield node }
          else
            next if visited.includes?(context)
            yield context if axis.descendant_or_self?
            next if attribute_like?(context)
            each_descendant(context) do |node|
              charge(1)
              yield node if visited.add?(node)
            end
          end
        end
      when .parent?
        visited = Set(Int32).new
        contexts.each do |context|
          parent = parent_of(context)
          yield parent if parent >= 0 && visited.add?(parent)
        end
      when .ancestor?, .ancestor_or_self?
        visited = Set(Int32).new
        contexts.each do |context|
          if axis.ancestor_or_self?
            next unless visited.add?(context)
            yield context
          end
          parent = parent_of(context)
          # Stop at an ancestor already reached: its ancestors were too.
          while parent >= 0 && visited.add?(parent)
            charge(1)
            yield parent
            parent = @document.data(parent).parent
          end
        end
      when .following_sibling?
        visited = Set(Int32).new
        contexts.each do |context|
          next if attribute_like?(context)
          sibling = @document.data(context).next_sibling
          # A later context's siblings were walked by an earlier one.
          while sibling >= 0 && visited.add?(sibling)
            charge(1)
            yield sibling
            sibling = @document.data(sibling).next_sibling
          end
        end
      when .preceding_sibling?
        visited = Set(Int32).new
        contexts.reverse_each do |context|
          next if attribute_like?(context)
          sibling = @document.data(context).previous_sibling
          while sibling >= 0 && visited.add?(sibling)
            charge(1)
            yield sibling
            sibling = @document.data(sibling).previous_sibling
          end
        end
      when .following?
        # following(c) holds every node after c's subtree, so the union is
        # following(c) for the context whose subtree ends first, in each tree.
        # Attributes of one element share their following start: it is found
        # once.
        each_tree_of(contexts) do |tree_contexts|
          best = earliest_following_context(tree_contexts)
          each_axis_node(best, axis) { |node| yield node } if best
        end
      when .preceding?
        # preceding(x) is contained in preceding(y) whenever y comes after
        # x in the same tree, so the union is preceding(last context) of each
        # tree.
        each_tree_of(contexts) do |tree_contexts|
          best = tree_contexts.max_by { |context| order_of(element_or_self(context)) }
          each_axis_node(best, axis) { |node| yield node }
        end
      end
    end

    # Yields the contexts of each tree together. An unlinked node and the nodes
    # under it are a tree of their own, and no axis leaves the tree of its
    # context.
    # collar: none, an internal class: spec/xml/xpath_axes_spec.cr tests what calls it
    private def each_tree_of(contexts : Array(Int32), & : Array(Int32) ->) : Nil
      return if contexts.empty?
      # Every edit that unlinks a node ends the index order.
      if @document.index_order?
        yield contexts
        return
      end
      tops = {} of Int32 => Int32
      contexts.group_by { |context| top_of(context, tops) }.each_value { |tree_contexts| yield tree_contexts }
    end

    # Returns the top of the tree that *node* is in. *tops* keeps the answer for
    # each node on the way, so a parent link is climbed once for all contexts.
    # collar: none, an internal class: spec/xml/xpath_axes_spec.cr tests what calls it
    private def top_of(node : Int32, tops : Hash(Int32, Int32)) : Int32
      climbed = [] of Int32
      current = element_or_self(node)
      charge(1)
      until tops.has_key?(current)
        climbed << current
        parent = @document.data(current).parent
        break if parent < 0
        charge(1)
        current = parent
      end
      top = tops[current]? || current
      climbed.each { |below| tops[below] = top }
      top
    end

    # Returns the element of an attribute or namespace node, and any other node
    # itself. An attribute that was unlinked has no element.
    # collar: none, an internal class: spec/xml/xpath_axes_spec.cr tests what calls it
    private def element_or_self(node : Int32) : Int32
      return node unless attribute_like?(node)
      element = parent_of(node)
      element >= 0 ? element : node
    end

    # Building the order keys fills one per arena slot, looks at each slot for
    # the top of a tree, visits each node and attribute, and climbs each parent
    # link at most once.
    private ORDER_KEY_PASSES = 4_i64

    private def order_of(node : Int32) : Int32
      charge(ORDER_KEY_PASSES * @document.node_count) unless @document.order_keys_ready?
      @document.order_key(node)
    end

    # Returns the context whose following axis starts first (nil for no
    # contexts). Each owner element of attribute contexts is examined once.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def earliest_following_context(contexts : Array(Int32)) : Int32?
      owners = Set(Int32).new
      best = nil
      best_order = Int32::MAX
      contexts.each do |context|
        charge(1)
        next if attribute_like?(context) && !owners.add?(element_or_self(context))
        start = following_start(context)
        order = start < 0 ? Int32::MAX : order_of(start)
        if best.nil? || order < best_order
          best = context
          best_order = order
        end
      end
      best
    end

    # Returns the first node of the following axis of *node*, or -1. Each
    # step of the climb is charged.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def following_start(node : Int32) : Int32
      if attribute_like?(node)
        # An attribute's following axis starts at its element's first
        # child, or else where the element's own following axis starts.
        node = element_or_self(node)
        first = @document.data(node).first_child
        return first if first >= 0
      end
      walker = node
      while walker >= 0
        charge(1)
        sibling = @document.data(walker).next_sibling
        return sibling if sibling >= 0
        walker = @document.data(walker).parent
      end
      -1
    end

    # Yields the nodes on *axis* from *node*, in axis order (reverse axes
    # yield the nearest node first).
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def each_axis_node(node : Int32, axis : Axis, &) : Nil
      case axis
      when .child?
        return if attribute_like?(node)
        child = @document.data(node).first_child
        while child >= 0
          charge(1)
          yield child
          child = @document.data(child).next_sibling
        end
      when .descendant?, .descendant_or_self?
        yield node if axis.descendant_or_self?
        return if attribute_like?(node)
        # each_descendant charges every node it visits.
        each_descendant(node) { |descendant| yield descendant }
      when .self?
        yield node
      when .parent?
        parent = parent_of(node)
        yield parent if parent >= 0
      when .ancestor?, .ancestor_or_self?
        yield node if axis.ancestor_or_self?
        parent = parent_of(node)
        while parent >= 0
          charge(1)
          yield parent
          parent = @document.data(parent).parent
        end
      when .attribute?
        return unless kind_of(node).element_node?
        attribute = @document.data(node).first_attribute
        while attribute >= 0
          charge(1)
          yield attribute if @document.kind(attribute).attribute_node?
          attribute = @document.data(attribute).next_sibling
        end
      when .namespace?
        each_namespace_node(node) { |namespace_node| yield namespace_node }
      when .following_sibling?
        return if attribute_like?(node)
        sibling = @document.data(node).next_sibling
        while sibling >= 0
          charge(1)
          yield sibling
          sibling = @document.data(sibling).next_sibling
        end
      when .preceding_sibling?
        return if attribute_like?(node)
        sibling = @document.data(node).previous_sibling
        while sibling >= 0
          charge(1)
          yield sibling
          sibling = @document.data(sibling).previous_sibling
        end
      when .following?
        each_following(node) { |following| yield following }
      when .preceding?
        preceding = each_preceding(node)
        # The second pass over the collected nodes: charged first.
        charge(preceding.size)
        preceding.reverse_each { |earlier| yield earlier }
      end
    end

    # Nodes a descendant walk visits per work charge.
    private WALK_CHUNK = 1024

    private def each_descendant(node : Int32, &) : Nil
      if @document.index_order?
        stop = @document.subtree_end(node) { charge(1) }
        current = node + 1
        while current < stop
          # Each chunk is charged before it is walked, so a long walk stops
          # between chunks and never runs past the budget.
          chunk_end = stop - current > WALK_CHUNK ? current + WALK_CHUNK : stop
          charge(chunk_end - current)
          while current < chunk_end
            yield current unless attribute_like?(current)
            current += 1
          end
        end
      else
        current = @document.following_in_order(node, node) { charge(1) }
        while current >= 0
          charge(1)
          yield current
          current = @document.following_in_order(current, node) { charge(1) }
        end
      end
    end

    private def each_following(node : Int32, &) : Nil
      current = following_start(node)
      while current >= 0
        charge(1)
        yield current
        current = @document.following_in_order(current, 0) { charge(1) }
      end
    end

    # Returns the preceding nodes in document order.
    # collar: none, an internal class: spec/xml/xpath_axes_spec.cr tests what calls it
    private def each_preceding(node : Int32) : Array(Int32)
      target = element_or_self(node)
      ancestors = Set(Int32).new
      parent = @document.data(target).parent
      top = target
      while parent >= 0
        charge(1)
        ancestors << parent
        top = parent
        parent = @document.data(parent).parent
      end
      result = [] of Int32
      # The walk starts below the top of the tree (the document node, or the
      # node that was unlinked), so it never meets the top itself.
      return result if target == top
      current = @document.following_in_order(top, top) { charge(1) }
      while current >= 0 && current != target
        charge(1)
        result << current unless ancestors.includes?(current)
        current = @document.following_in_order(current, top) { charge(1) }
      end
      result
    end

    # --- Operators ------------------------------------------------------------

    private def evaluate_binary(expression : BinaryExpr, node : Int32, position : Int32, size : Int32) : Result
      operator = expression.operator
      case operator
      when "or"
        return true if to_boolean(evaluate(expression.left, node, position, size))
        return to_boolean(evaluate(expression.right, node, position, size))
      when "and"
        return false unless to_boolean(evaluate(expression.left, node, position, size))
        return to_boolean(evaluate(expression.right, node, position, size))
      end
      left = evaluate(expression.left, node, position, size)
      right = evaluate(expression.right, node, position, size)
      @offset = expression.offset
      case operator
      when "|"
        left_nodes = node_set(left, "'|'")
        right_nodes = node_set(right, "'|'")
        charge(left_nodes.size + right_nodes.size)
        union = left_nodes + right_nodes
        sort_unique(union)
      when "=", "!=", "<", "<=", ">", ">="
        compare(operator, left, right)
      when "+"
        to_number(left) + to_number(right)
      when "-"
        to_number(left) - to_number(right)
      when "*"
        to_number(left) * to_number(right)
      when "div"
        to_number(left) / to_number(right)
      when "mod"
        dividend = to_number(left)
        divisor = to_number(right)
        dividend.nan? || divisor.nan? || divisor == 0 ? Float64::NAN : dividend - divisor * (dividend / divisor).trunc
      else
        raise XPathError.new("Unknown operator #{operator}")
      end
    end

    # Compares per XPath 1.0 section 3.4, in time linear in the sizes of the
    # operands.
    private def compare(operator : String, left : Result, right : Result) : Bool
      if left.is_a?(Array(Int32)) && right.is_a?(Array(Int32))
        return compare_node_sets(operator, left, right)
      end
      if left.is_a?(Array(Int32))
        return compare_atoms(operator, to_boolean(left), right) if right.is_a?(Bool)
        return left.any? { |node| compare_atoms(operator, node_atom(node, right), right) }
      end
      if right.is_a?(Array(Int32))
        return compare_atoms(operator, left, to_boolean(right)) if left.is_a?(Bool)
        return right.any? { |node| compare_atoms(operator, left, node_atom(node, left)) }
      end
      compare_atoms(operator, left, right)
    end

    # Node set against node set: true when some pair of string values (for
    # `=` and `!=`) or numbers (for the relational operators) satisfies the
    # operator.
    private def compare_node_sets(operator : String, left : Array(Int32), right : Array(Int32)) : Bool
      return false if left.empty? || right.empty?
      case operator
      when "="
        # Hashing each value is one more pass over it: charged first.
        right_values = Set(String).new
        right.each { |node| right_values << hashed(string_value(node)) }
        left.any? { |node| right_values.includes?(hashed(string_value(node))) }
      when "!="
        # Some pair differs unless both sides hold one and the same value.
        first = string_value(right[0])
        right_distinct = right.any? { |node| differs?(string_value(node), first) }
        return true if right_distinct
        left.any? { |node| differs?(string_value(node), first) }
      else
        left_low, left_high = number_range(left)
        right_low, right_high = number_range(right)
        return false if left_low.nan? || right_low.nan?
        case operator
        when "<"  then left_low < right_high
        when "<=" then left_low <= right_high
        when ">"  then left_high > right_low
        else           left_high >= right_low
        end
      end
    end

    # Charges comparing *value* with *other*, then compares them.
    private def differs?(value : String, other : String) : Bool
      charge(Math.min(value.bytesize, other.bytesize) + 1)
      value != other
    end

    # Charges hashing *value* and comparing it with an equal entry (a set
    # insertion or lookup does both), and returns it.
    private def hashed(value : String) : String
      charge(2_i64 * value.bytesize)
      value
    end

    # Returns the smallest and largest number among the nodes' values,
    # ignoring NaN (comparisons with NaN are false); NaN, NaN when every
    # value is NaN.
    private def number_range(nodes : Array(Int32)) : {Float64, Float64}
      low = Float64::NAN
      high = Float64::NAN
      nodes.each do |node|
        value = string_value(node)
        # Converting passes over the value a bounded number of times.
        charge(2_i64 * value.bytesize)
        number = XPath.string_to_number(value)
        next if number.nan?
        low = number if low.nan? || number < low
        high = number if high.nan? || number > high
      end
      {low, high}
    end

    # Converts node *node* to the type of *other* for comparison.
    private def node_atom(node : Int32, other : Result) : Result
      value = string_value(node)
      return value unless other.is_a?(Float64)
      # Converting passes over the value a bounded number of times.
      charge(2_i64 * value.bytesize)
      XPath.string_to_number(value)
    end

    private def compare_atoms(operator : String, left : Result, right : Result) : Bool
      if operator == "=" || operator == "!="
        equal = if left.is_a?(Bool) || right.is_a?(Bool)
                  to_boolean(left) == to_boolean(right)
                elsif left.is_a?(Float64) || right.is_a?(Float64)
                  to_number(left) == to_number(right)
                else
                  left_string = to_string(left)
                  right_string = to_string(right)
                  # Literals are compared again for every context node.
                  charge(Math.min(left_string.bytesize, right_string.bytesize) + 1)
                  left_string == right_string
                end
        return operator == "=" ? equal : !equal
      end
      left_number = to_number(left)
      right_number = to_number(right)
      case operator
      when "<"  then left_number < right_number
      when "<=" then left_number <= right_number
      when ">"  then left_number > right_number
      else           left_number >= right_number
      end
    end

    # --- Conversions ----------------------------------------------------------

    private def text_continuation?(node : Int32, kind : Node::Type) : Bool
      return false unless kind.text_node? || kind.cdata_section_node?
      previous = @document.data(node).previous_sibling
      return false if previous < 0
      previous_kind = @document.kind(previous)
      previous_kind.text_node? || previous_kind.cdata_section_node?
    end

    # Returns the XPath string value of *node*, charging the nodes walked
    # and the bytes copied.
    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    def string_value(node : Int32) : String
      kind = kind_of(node)
      if kind.element_node? || kind.document_node?
        return String.build do |io|
          each_text_in_subtree(node) { |bytes| io.write(bytes) }
        end
      end
      if kind.text_node? || kind.cdata_section_node?
        return String.build do |io|
          current = node
          while current >= 0
            current_kind = @document.kind(current)
            break unless current_kind.text_node? || current_kind.cdata_section_node?
            bytes = @document.value_bytes(current)
            charge(1 + bytes.size)
            io.write(bytes)
            current = @document.data(current).next_sibling
          end
        end
      end
      bytes = namespace_node?(node) ? @document.bound_uri_bytes(namespace_node(node).declaration) : @document.value_bytes(node)
      charge(1 + bytes.size)
      String.new(bytes)
    end

    private def each_text_in_subtree(node : Int32, & : Bytes ->) : Nil
      if @document.index_order?
        stop = @document.subtree_end(node) { charge(1) }
        current = node + 1
        while current < stop
          kind = @document.kind(current)
          if kind.text_node? || kind.cdata_section_node?
            bytes = @document.value_bytes(current)
            charge(1 + bytes.size)
            yield bytes
          else
            charge(1)
          end
          current += 1
        end
      else
        current = @document.following_in_order(node, node) { charge(1) }
        while current >= 0
          kind = @document.kind(current)
          if kind.text_node? || kind.cdata_section_node?
            bytes = @document.value_bytes(current)
            charge(1 + bytes.size)
            yield bytes
          else
            charge(1)
          end
          current = @document.following_in_order(current, node) { charge(1) }
        end
      end
    end

    def to_string(result : Result) : String
      case result
      when String
        result
      when Float64
        XPath.number_to_string(result)
      when Bool
        result ? "true" : "false"
      else
        result.empty? ? "" : string_value(result.first)
      end
    end

    def to_number(result : Result) : Float64
      case result
      when Float64
        result
      when Bool
        result ? 1.0 : 0.0
      when String
        # Conversion passes over the digits twice (skip, then significant
        # digits): both charged first.
        charge(2_i64 * result.bytesize)
        XPath.string_to_number(result)
      else
        text = to_string(result)
        charge(2_i64 * text.bytesize)
        XPath.string_to_number(text)
      end
    end

    def to_boolean(result : Result) : Bool
      case result
      when Bool
        result
      when Float64
        !(result == 0 || result.nan?)
      when String
        !result.empty?
      else
        !result.empty?
      end
    end

    # --- Functions ------------------------------------------------------------

    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def call_function(call : FunctionCall, node : Int32, position : Int32, size : Int32) : Result
      arguments = call.list_of_arguments
      case call.name
      when "last"
        size.to_f64
      when "position"
        position.to_f64
      when "count"
        node_set(evaluate(arguments[0], node, position, size), "count()").size.to_f64
      when "id"
        elements_with_ids(evaluate(arguments[0], node, position, size))
      when "lang"
        in_language?(node, string_argument(arguments, 0, node, position, size))
      when "local-name", "namespace-uri", "name"
        target = optional_node(arguments, node, position, size)
        target ? node_name_function(call.name, target) : ""
      when "string"
        arguments.empty? ? string_value(node) : to_string(evaluate(arguments[0], node, position, size))
      when "concat"
        String.build do |io|
          arguments.each do |argument|
            text = to_string(evaluate(argument, node, position, size))
            charge(text.bytesize)
            io << text
          end
        end
      when "starts-with"
        text = string_argument(arguments, 0, node, position, size)
        prefix = string_argument(arguments, 1, node, position, size)
        charge(prefix.bytesize)
        text.starts_with?(prefix)
      when "contains"
        text = string_argument(arguments, 0, node, position, size)
        !search(text, string_argument(arguments, 1, node, position, size)).nil?
      when "substring-before"
        text = string_argument(arguments, 0, node, position, size)
        found = search(text, string_argument(arguments, 1, node, position, size))
        return "" unless found
        # The prefix copy is charged before it happens.
        charge(found)
        text.byte_slice(0, found)
      when "substring-after"
        text = string_argument(arguments, 0, node, position, size)
        needle = string_argument(arguments, 1, node, position, size)
        found = search(text, needle)
        return "" unless found
        # The search stopped at the match: the suffix copy is charged here.
        charge(text.bytesize - found - needle.bytesize)
        text.byte_slice(found + needle.bytesize)
      when "substring"
        substring(arguments, node, position, size)
      when "string-length"
        text = arguments.empty? ? string_value(node) : string_argument(arguments, 0, node, position, size)
        charge(text.bytesize)
        text.size.to_f64
      when "normalize-space"
        text = arguments.empty? ? string_value(node) : string_argument(arguments, 0, node, position, size)
        # One pass to scan and one to copy the output, which is never longer.
        charge(2_i64 * text.bytesize)
        XPath.normalize_space(text)
      when "translate"
        translate(arguments, node, position, size)
      when "not"
        !to_boolean(evaluate(arguments[0], node, position, size))
      when "true"
        true
      when "false"
        false
      when "boolean"
        to_boolean(evaluate(arguments[0], node, position, size))
      when "number"
        arguments.empty? ? to_number(string_value(node)) : to_number(evaluate(arguments[0], node, position, size))
      when "sum"
        node_set(evaluate(arguments[0], node, position, size), "sum()").sum(0.0) { |summed_node| to_number(string_value(summed_node)) }
      when "floor"
        to_number(evaluate(arguments[0], node, position, size)).floor
      when "ceiling"
        to_number(evaluate(arguments[0], node, position, size)).ceil
      when "round"
        XPath.round(to_number(evaluate(arguments[0], node, position, size)))
      else
        raise XPathError.new("Unknown XPath function #{XPath.quote(call.name)}")
      end
    end

    # id(): the elements whose unique ID is one of the names in *wanted*, a
    # list separated by white space. A node set gives the names in the string
    # value of each of its nodes (XPath 1.0 section 4.1).
    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def elements_with_ids(wanted : Result) : Array(Int32)
      found = [] of Int32
      if wanted.is_a?(Array(Int32))
        wanted.each { |node| add_elements_with_ids(string_value(node), found) }
      else
        add_elements_with_ids(to_string(wanted), found)
      end
      sort_unique(found)
    end

    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def add_elements_with_ids(names : String, found : Array(Int32)) : Nil
      # The names are scanned, copied twice, hashed and compared.
      charge(5_i64 * names.bytesize + 1)
      elements = @elements_by_id ||= read_unique_ids
      return if elements.empty?
      XPath.normalize_space(names).split(' ', remove_empty: true) do |name|
        element = elements[name]?
        found << element.to_i32 if element
      end
    end

    # Reads the attributes that the DTD declares with type ID. When two
    # elements have the same ID, the first one in document order keeps it
    # (XPath 1.0 section 5.2.1).
    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def read_unique_ids : Hash(String, UInt32)
      elements = {} of String => UInt32
      dtd = @document.dtd
      return elements unless dtd.declares_ids?
      each_descendant(0) do |node|
        next unless @document.kind(node).element_node?
        element = @document.data(node)
        next unless dtd.declares_attributes?(element.name_id)
        each_attribute(element) do |index, attribute|
          declaration = dtd.attribute_declaration(element.name_id, attribute.name_id)
          next unless declaration && declaration.type.id?
          # The value is copied, hashed and compared.
          charge(3_i64 * @document.value_bytes(index).size)
          id = @document.value_string(index)
          elements[id] = node.to_u32 unless elements.has_key?(id)
        end
      end
      elements
    end

    # Yields each attribute of *element* with its index, charging each.
    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def each_attribute(element : Document::NodeData, & : Int32, Document::NodeData ->) : Nil
      index = element.first_attribute
      while index >= 0
        charge(1)
        attribute = @document.data(index)
        yield index, attribute if attribute.kind.attribute_node?
        index = attribute.next_sibling
      end
    end

    # lang(): whether the nearest `xml:lang` on *node* or an ancestor names
    # *language* or one of its sublanguages, in any case (XPath 1.0 section
    # 4.3). An empty `xml:lang` says that the language is not known.
    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def in_language?(node : Int32, language : String) : Bool
      # Both names are hashed and compared.
      charge(2_i64 * (XML_LANG.bytesize + Reader::XML_NAMESPACE.bytesize) + 2)
      name_id = @names.lookup((@namespace_aware ? "lang" : XML_LANG).to_slice)
      uri_id = @namespace_aware ? @names.lookup(Reader::XML_NAMESPACE.to_slice) : NameTable::EMPTY_ID
      return false if name_id < 0 || uri_id < 0
      current = namespace_node?(node) ? parent_of(node) : node
      while current >= 0
        charge(1)
        record = @document.data(current)
        if record.kind.element_node?
          each_attribute(record) do |index, attribute|
            next unless attribute.namespace_uri_id == uri_id && @document.split_local_id(attribute.name_id) == name_id
            return same_language?(@document.value_bytes(index), language.to_slice)
          end
        end
        current = record.parent
      end
      false
    end

    private XML_LANG = "xml:lang"

    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def same_language?(declared : Bytes, wanted : Bytes) : Bool
      return false if declared.size < wanted.size
      charge(wanted.size)
      return false unless wanted.each_with_index.all? { |byte, index| lowercase(byte) == lowercase(declared[index]) }
      declared.size == wanted.size || declared[wanted.size] == '-'.ord
    end

    # Language tags are ASCII, so only A to Z have a case.
    # collar: none, an internal class: spec/xml/xpath_id_lang_spec.cr tests the expressions that call it
    private def lowercase(byte : UInt8) : UInt8
      byte.in?(65_u8..90_u8) ? byte + 32_u8 : byte
    end

    # Returns the byte offset of *needle* in *text*, in linear time.
    private def search(text : String, needle : String) : Int32?
      Core::ByteSearch.index(text.to_slice, needle.to_slice) { |steps| charge(steps) }
    end

    private def string_argument(arguments : Array(Expr), index : Int32, node : Int32, position : Int32, size : Int32) : String
      to_string(evaluate(arguments[index], node, position, size))
    end

    private def optional_node(arguments : Array(Expr), node : Int32, position : Int32, size : Int32) : Int32?
      return node if arguments.empty?
      node_set(evaluate(arguments[0], node, position, size), "a name function").first?
    end

    # collar: none, an internal class: spec/xml/xpath_namespace_axis_spec.cr tests what calls it
    private def node_name_function(name : String, node : Int32) : String
      if namespace_node?(node)
        return name == "namespace-uri" ? "" : @names[@document.bound_prefix_id(namespace_node(node).declaration)]
      end
      kind = @document.kind(node)
      record = @document.data(node)
      case name
      when "namespace-uri"
        return "" unless kind.element_node? || kind.attribute_node?
        @names[record.namespace_uri_id]
      when "local-name"
        return @names[record.name_id] if kind.pi_node?
        return "" unless kind.element_node? || kind.attribute_node?
        # Without namespace processing a name has no local part to split
        # off (and splitting would intern uncharged work).
        return @names[record.name_id] unless @namespace_aware
        @names[@document.split_local_id(record.name_id)]
      else
        return @names[record.name_id] if kind.pi_node? || kind.element_node? || kind.attribute_node?
        ""
      end
    end

    private def substring(arguments : Array(Expr), node : Int32, position : Int32, size : Int32) : String
      text = string_argument(arguments, 0, node, position, size)
      # One pass to scan and one to copy the output, which is never longer.
      charge(2_i64 * text.bytesize)
      start = XPath.round(to_number(evaluate(arguments[1], node, position, size)))
      finish = if arguments.size > 2
                 start + XPath.round(to_number(evaluate(arguments[2], node, position, size)))
               else
                 Float64::INFINITY
               end
      String.build do |io|
        text.each_char_with_index do |char, offset|
          character_position = (offset + 1).to_f64
          io << char if character_position >= start && character_position < finish
        end
      end
    end

    # translate(text, from, to): one hash lookup per character of *text*.
    private def translate(arguments : Array(Expr), node : Int32, position : Int32, size : Int32) : String
      text = string_argument(arguments, 0, node, position, size)
      from = string_argument(arguments, 1, node, position, size)
      replacement = string_argument(arguments, 2, node, position, size)
      # The output can be up to four bytes per input byte when a one-byte
      # character maps to a four-byte replacement; each text character
      # also takes two map operations, and each `from` character a lookup
      # and an insertion.
      charge(7_i64 * text.bytesize + 3_i64 * from.bytesize + replacement.bytesize)
      to = replacement.chars
      mapping = {} of Char => Char?
      from.each_char_with_index do |char, index|
        mapping[char] = to[index]? unless mapping.has_key?(char)
      end
      String.build do |io|
        text.each_char do |char|
          if mapping.has_key?(char)
            replacement = mapping[char]
            io << replacement if replacement
          else
            io << char
          end
        end
      end
    end
  end
end
