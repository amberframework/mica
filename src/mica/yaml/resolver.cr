module Mica::YAML
  # What to do when a mapping names the same key twice. Two keys are the
  # same when their values are equal: `1` and `0x1` are one key.
  enum DuplicateKeys
    # The later value replaces the earlier one (what libyaml-based
    # parsers do).
    LastWins
    # Raise `SyntaxError` at the second key, because the keys of a mapping
    # are unique (YAML 1.2.2 section 3.2.1.1).
    Reject

    # What a parse in *dialect* does unless the caller chooses.
    def self.default_for(dialect : Dialect) : DuplicateKeys
      dialect.yaml12? ? Reject : LastWins
    end
  end

  # Turns a composed node graph into `Any` values under a `Schema`, with
  # an explicit stack. A node reached through several aliases is converted
  # once and shared.
  #
  # With *merge_keys*, a mapping entry whose key is the plain scalar `<<`
  # merges its value (a mapping, or a sequence of mappings) into the
  # mapping: keys the mapping writes itself always win, and among merged
  # mappings the first one to name a key wins. Each merged entry counts
  # against `max_alias_expansion`.
  #
  # :nodoc:
  class Resolver
    private STR_TAG   = "tag:yaml.org,2002:str"
    private INT_TAG   = "tag:yaml.org,2002:int"
    private FLOAT_TAG = "tag:yaml.org,2002:float"
    private BOOL_TAG  = "tag:yaml.org,2002:bool"
    private NULL_TAG  = "tag:yaml.org,2002:null"
    private MERGE_TAG = "tag:yaml.org,2002:merge"

    private class Frame
      getter node : Node
      getter any : Any
      property index : UInt32 = 0_u32
      property key : Any?
      # True once the mapping wrote `<<` as a merge key, whatever its value is.
      property? merge_key_written : Bool = false
      # The keys that only a merge has written so far. The mapping may still
      # write each of them once itself.
      getter keys_from_merge : Set(Any) { Set(Any).new }

      def initialize(@node : Node, @any : Any)
      end
    end

    def initialize(@schema : Schema, @merge_keys : Bool, @duplicate_keys : DuplicateKeys, @limits : ParseLimits,
                   @meter : Core::WorkMeter)
      @memo = {} of UInt64 => Any
      @stack = [] of Frame
      @merged = 0_u64
    end

    # Returns the value of the graph under *root*.
    def resolve(root : Node) : Any
      result = value_of(root)
      while frame = @stack.last?
        node = frame.node
        if node.is_a?(Sequence)
          if frame.index < node.list_of_items.size
            child = node.list_of_items[frame.index]
            frame.index += 1
            frame.any.as_a << value_of(child)
          else
            @stack.pop
          end
        elsif node.is_a?(Mapping)
          step_mapping(frame, node)
        end
      end
      result
    end

    # Moves a mapping frame one step: converts the next key, or the value
    # after it, and stores the pair once both are complete (a collection
    # used as a key is filled before it is hashed).
    #
    # collar: none, an internal class: spec/yaml/unique_keys_spec.cr tests it through `parse`
    private def step_mapping(frame : Frame, node : Mapping) : Nil
      if frame.index >= node.list_of_pairs.size
        @stack.pop
        return
      end
      key_node, value_node = node.list_of_pairs[frame.index]
      key = frame.key
      unless key
        frame.key = value_of(key_node)
        return
      end
      was_open = @stack.size
      value = value_of(value_node)
      if @stack.size > was_open
        # The value is a collection that is not filled yet: finish it
        # first. It is memoized, so the next visit takes the branch below.
        return
      end
      frame.key = nil
      frame.index += 1
      store(frame, key_node, key, value)
    end

    # collar: none, an internal class: spec/yaml/unique_keys_spec.cr tests it through `parse`
    private def store(frame : Frame, key_node : Node, key : Any, value : Any) : Nil
      if @merge_keys && merge_key?(key_node)
        # `<<` is a key like any other, so a mapping has it once; several
        # mappings are merged with a sequence.
        reject(key_node) if @duplicate_keys.reject? && frame.merge_key_written?
        frame.merge_key_written = true
        raw = value.raw
        if raw.is_a?(Hash)
          merge(frame, raw, key_node)
          return
        elsif raw.is_a?(Array) && raw.all?(&.raw.is_a?(Hash))
          raw.each { |merged_mapping| merge(frame, merged_mapping.as_h, key_node) }
          return
        end
      end
      hash = frame.any.as_h
      reject(key_node) if @duplicate_keys.reject? && hash.has_key?(key) && !frame.keys_from_merge.delete(key)
      hash[key] = value
    end

    # collar: none, an internal class: spec/yaml/unique_keys_spec.cr tests it through `parse`
    private def reject(key_node : Node) : NoReturn
      raise SyntaxError.new("found duplicate key", key_node.position)
    end

    private def merge_key?(node : Node) : Bool
      return false unless node.is_a?(Scalar) && node.value == "<<"
      tag = node.tag
      tag ? tag == MERGE_TAG : node.style.plain?
    end

    # collar: none, an internal class: spec/yaml/unique_keys_spec.cr tests it through `parse`
    private def merge(frame : Frame, other : Hash(Any, Any), key_node : Node) : Nil
      @merged += other.size
      if @merged > @limits.max_alias_expansion
        raise ParseLimitError.new("Merge keys copy more than max_alias_expansion (#{@limits.max_alias_expansion}) entries",
          key_node.position, "max_alias_expansion")
      end
      @meter.enforce("while merging") { key_node.position } if @meter.charge(other.size)
      hash = frame.any.as_h
      other.each do |key, value|
        next if hash.has_key?(key)
        hash[key] = value
        frame.keys_from_merge << key if @duplicate_keys.reject?
      end
    end

    # Returns the value of *node*: a scalar's at once, a collection's as an
    # empty array or hash that the main loop fills (pushed on the stack the
    # first time it is seen).
    private def value_of(node : Node) : Any
      if node.is_a?(Scalar)
        return scalar_value(node)
      end
      id = node.object_id
      if known = @memo[id]?
        return known
      end
      @meter.enforce("while resolving") { node.position } if @meter.charge(1)
      if node.is_a?(Sequence)
        any = Any.new(Array(Any).new(node.list_of_items.size))
        @memo[id] = any
        @stack << Frame.new(node, any)
        any
      elsif node.is_a?(Mapping)
        any = Any.new(Hash(Any, Any).new(initial_capacity: node.list_of_pairs.size))
        @memo[id] = any
        @stack << Frame.new(node, any)
        any
      else
        raise Mica::Error.new("Unknown node type")
      end
    end

    private def scalar_value(node : Scalar) : Any
      tag = node.tag
      text = node.value
      if tag.nil?
        return Any.new(node.style.plain? ? @schema.resolve(text) : text)
      end
      return Any.new(text) if @schema.fail_safe? || tag == STR_TAG || tag == "!"
      value = Schema::Core.resolve(text)
      if tag == INT_TAG
        return Any.new(value) if value.is_a?(Int64)
      elsif tag == FLOAT_TAG
        return Any.new(value.to_f64) if value.is_a?(Int64)
        return Any.new(value) if value.is_a?(Float64)
      elsif tag == BOOL_TAG
        return Any.new(value) if value.is_a?(Bool)
      elsif tag == NULL_TAG
        return Any.new(nil) if value.nil?
      else
        # An application tag this schema does not know: keep the text.
        return Any.new(text)
      end
      raise SyntaxError.new("found a scalar that does not match its tag #{Core.quote(tag)}", node.position)
    end
  end
end
