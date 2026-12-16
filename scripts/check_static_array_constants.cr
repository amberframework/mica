# Finds tables of more than LIMIT bytes that a program fills one element
# at a time when it starts:
#
# - a constant or class variable (assigned, declared with a type and an
#   initializer, or made by `class_getter`, `class_property` or
#   `class_setter`) whose initializer produces a `StaticArray`: directly,
#   through a `begin` block, an `if`, `unless`, `case` or ternary, a method
#   with a declared return type, or a struct that holds one (in its own
#   fields, in a nested struct's fields, or in a `record`'s fields);
# - a method whose declared return type is such a value;
# - a constant holding a `Bytes[...]` or `Slice[...]` literal.
#
# LLVM moves a `StaticArray` value one element at a time, and a `Slice`
# literal stores each element, so each of these puts a basic block of
# thousands of instructions into the constant's initializer (inlined into
# `main` in a release build) and costs seconds of instruction selection and
# kilobytes of code in every release build that reaches it. CRC32::TABLES
# (8 KiB) alone added about 5.5 s and 60 KB.
#
# Build a computed table in static storage instead: declare
# `@@storage = uninitialized StaticArray(UInt32, 2048)` (no copy, no
# collector heap), fill it through `Slice.new(pointerof(@@storage).as(UInt32*), 2048)`,
# and make the constant `Slice.new(pointer, 2048, read_only: true)`. Write a
# literal table as read-only data (`Slice(UInt8).literal(...)`).
#
# ```console
# $ crystal run scripts/check_static_array_constants.cr -- src
# src/mica/deflate/checksum.cr:11:5: Mica::Deflate::CRC32::TABLES builds 8192 bytes of StaticArray by value
# 1 table over 1024 bytes filled one element at a time in 236 files
# ```
#
# Names are resolved the way Crystal looks them up: a struct, constant or
# method named in a namespace is looked for there, then in each enclosing
# namespace. What the check does not see, by design of a source-only check:
#
# - code under `{% ... %}` and macros other than `record`, `class_getter`,
#   `class_property` and `class_setter` (their expansion is not evaluated);
# - a method called on an expression other than a type or `self`
#   (`object.table`), an instance method, and a method without a declared
#   return type: the receiver's type or the result's type is unknown;
# - types reached only through `alias`, `include` or a generic struct's
#   type arguments (a generic struct's own fields count: `Gen(Int32).new`
#   is sized like `Gen.new`).
#
# A tuple or named tuple literal counts the StaticArrays its elements build.
#
# Sizes come from the source: element types are the numeric primitives (a
# pointer or reference counts 8 bytes), and an array length is a number
# literal or an integer constant. A line holding the comment
# `# mica: static array by value`, or a comment-only line above it holding
# it, is passed over. The marker counts only as a comment: inside a string
# literal (on the line, or on a line of a multi-line string) it does not.
#
# Exits 1 when a value is found, 0 otherwise.
require "compiler/crystal/syntax"

module CheckStaticArrayConstants
  LIMIT  = 1024
  MARKER = "# mica: static array by value"

  CLASS_VARIABLE_MACROS = %w(class_getter class_getter? class_getter! class_property class_property?
    class_property! class_setter)

  BYTES_OF_PRIMITIVE = {
    "Bool" => 1, "UInt8" => 1, "Int8" => 1, "UInt16" => 2, "Int16" => 2,
    "UInt32" => 4, "Int32" => 4, "Float32" => 4, "Char" => 4,
    "UInt64" => 8, "Int64" => 8, "Float64" => 8, "UInt128" => 16, "Int128" => 16,
  }

  BYTES_OF_NUMBER_KIND = {
    Crystal::NumberKind::I8 => 1, Crystal::NumberKind::U8 => 1,
    Crystal::NumberKind::I16 => 2, Crystal::NumberKind::U16 => 2,
    Crystal::NumberKind::I32 => 4, Crystal::NumberKind::U32 => 4, Crystal::NumberKind::F32 => 4,
    Crystal::NumberKind::I64 => 8, Crystal::NumberKind::U64 => 8, Crystal::NumberKind::F64 => 8,
    Crystal::NumberKind::I128 => 16, Crystal::NumberKind::U128 => 16,
  }

  record Finding, path : String, line_number : Int32, column_number : Int32, message : String

  record SourceFile, path : String, lines : Array(String), tree : Crystal::ASTNode

  # The names a type path or method can refer to from *scope*, innermost
  # namespace first (`::X` refers only to the top level).
  def self.candidates(list_of_names : Array(String), scope : Array(String), global : Bool = false) : Array(String)
    return [list_of_names.join("::")] if global

    (0..scope.size).reverse_each.map { |depth| (scope[0, depth] + list_of_names).join("::") }.to_a
  end

  def self.static_array_type?(node : Crystal::ASTNode) : Bool
    node.is_a?(Crystal::Generic) && node.name.to_s.lchop("::") == "StaticArray"
  end

  # What the first pass learns from every file: integer constants, the
  # bytes of StaticArray each struct holds (directly or in nested structs),
  # and each class method's declared return type, all by full name.
  class Facts
    getter integer_constants = {} of String => Int64
    # Bytes of StaticArray in each struct, by instance variable.
    getter struct_fields = {} of String => Hash(String, Crystal::ASTNode)
    getter return_types = {} of String => {Crystal::ASTNode, Array(String)}

    # The size of a value of the type, or nil when it cannot be told.
    def bytes_of_type(node : Crystal::ASTNode, scope : Array(String)) : Int64?
      if node.is_a?(Crystal::Generic)
        name = node.name.to_s.lchop("::")
        if name == "StaticArray" && node.type_vars.size == 2
          element = bytes_of_type(node.type_vars[0], scope) || 8_i64
          length = integer_value(node.type_vars[1], scope)
          return length ? element * length : nil
        end
        return 8_i64 if name == "Pointer"
        if name == "Tuple"
          return node.type_vars.sum { |type_var| bytes_of_type(type_var, scope) || 8_i64 }
        end
        return nil
      end
      if node.is_a?(Crystal::Path)
        if node.names.size == 1 && (primitive = BYTES_OF_PRIMITIVE[node.names.first]?)
          return primitive.to_i64
        end
        return struct_bytes(node, scope)
      end
      nil
    end

    # The bytes of StaticArray a value of the type holds: all of it for a
    # StaticArray, the StaticArray fields of a struct, nil otherwise.
    def static_array_bytes_of_type(node : Crystal::ASTNode, scope : Array(String)) : Int64?
      return bytes_of_type(node, scope) if CheckStaticArrayConstants.static_array_type?(node)
      return struct_bytes(node, scope) if node.is_a?(Crystal::Path)

      nil
    end

    def struct_name(path : Crystal::Path, scope : Array(String)) : String?
      CheckStaticArrayConstants.candidates(path.names, scope, path.global?).find { |name| struct_fields.has_key?(name) }
    end

    def struct_bytes(path : Crystal::Path, scope : Array(String), seen = [] of String) : Int64?
      name = struct_name(path, scope)
      return nil unless name
      return 0_i64 if seen.includes?(name)

      struct_scope = name.split("::")
      struct_fields[name].values.sum do |field_type|
        if CheckStaticArrayConstants.static_array_type?(field_type)
          bytes_of_type(field_type, struct_scope) || 0_i64
        elsif field_type.is_a?(Crystal::Path)
          struct_bytes(field_type, struct_scope, seen + [name]) || 0_i64
        else
          0_i64
        end
      end
    end

    def return_type(list_of_names : Array(String), method_name : String, scope : Array(String),
                    global : Bool = false) : {Crystal::ASTNode, Array(String)}?
      CheckStaticArrayConstants.candidates(list_of_names, scope, global).each do |owner|
        if found = return_types["#{owner}.#{method_name}"]?
          return found
        end
      end
      nil
    end

    def integer_value(node : Crystal::ASTNode, scope : Array(String)) : Int64?
      if node.is_a?(Crystal::NumberLiteral)
        return node.value.gsub('_', "").to_i64?
      end
      if node.is_a?(Crystal::Path)
        CheckStaticArrayConstants.candidates(node.names, scope, node.global?).each do |name|
          if value = integer_constants[name]?
            return value
          end
        end
        return nil
      end
      if node.is_a?(Crystal::Call) && (left = node.obj) && node.args.size == 1
        left_value = integer_value(left, scope)
        right_value = integer_value(node.args[0], scope)
        return nil unless left_value && right_value

        case node.name
        when "+"  then return left_value + right_value
        when "-"  then return left_value - right_value
        when "*"  then return left_value * right_value
        when "//" then return right_value == 0 ? nil : left_value // right_value
        when "<<" then return left_value << right_value
        end
      end
      nil
    end
  end

  # Tracks the namespace a visitor is in.
  abstract class ScopedVisitor < Crystal::Visitor
    @scope = [] of String

    private def within(path : Crystal::Path, &) : Nil
      saved = @scope
      @scope = path.global? ? path.names.dup : @scope + path.names
      yield
      @scope = saved
    end
  end

  # First pass: collects the facts.
  class FactCollector < ScopedVisitor
    def initialize(@facts : Facts)
      @struct_names = [] of String?
    end

    def visit(node : Crystal::ModuleDef) : Bool
      within(node.name) do
        @struct_names << nil
        node.body.accept(self)
        @struct_names.pop
      end
      false
    end

    def visit(node : Crystal::ClassDef) : Bool
      within(node.name) do
        name = @scope.join("::")
        if node.struct?
          @facts.struct_fields[name] ||= {} of String => Crystal::ASTNode
          @struct_names << name
        else
          @struct_names << nil
        end
        node.body.accept(self)
        @struct_names.pop
      end
      false
    end

    def visit(node : Crystal::TypeDeclaration) : Bool
      variable = node.var
      add_field(variable.name, node.declared_type) if variable.is_a?(Crystal::InstanceVar)
      false
    end

    def visit(node : Crystal::Assign) : Bool
      target = node.target
      if target.is_a?(Crystal::Path)
        if value = @facts.integer_value(node.value, @scope)
          @facts.integer_constants[(@scope + target.names).join("::")] = value
        end
      elsif target.is_a?(Crystal::InstanceVar)
        if field_type = type_of_value(node.value)
          add_field(target.name, field_type)
        end
      end
      false
    end

    # `@name = uninitialized T` in a struct body.
    def visit(node : Crystal::UninitializedVar) : Bool
      variable = node.var
      add_field(variable.name, node.declared_type) if variable.is_a?(Crystal::InstanceVar)
      false
    end

    def visit(node : Crystal::Def) : Bool
      if (return_type = node.return_type) && node.receiver
        @facts.return_types["#{@scope.join("::")}.#{node.name}"] = {return_type, @scope}
      end
      if node.name == "initialize" && @struct_names.last?
        node.body.accept(InstanceAssignFinder.new do |name, value|
          if field_type = type_of_value(value)
            add_field(name, field_type)
          end
        end)
      end
      false
    end

    # `record Name, field : Type, ...`
    def visit(node : Crystal::Call) : Bool
      return true unless node.name == "record" && node.obj.nil?

      name_node = node.args.first?
      return false unless name_node.is_a?(Crystal::Path)

      within(name_node) do
        name = @scope.join("::")
        @facts.struct_fields[name] ||= {} of String => Crystal::ASTNode
        @struct_names << name
        node.args.skip(1).each do |argument|
          if argument.is_a?(Crystal::TypeDeclaration) && (variable = argument.var).is_a?(Crystal::Var)
            add_field("@#{variable.name}", argument.declared_type)
          end
        end
        @struct_names.pop
      end
      false
    end

    def visit(node : Crystal::ASTNode) : Bool
      true
    end

    # The type a field initializer gives the field, when the source says.
    private def type_of_value(value : Crystal::ASTNode) : Crystal::ASTNode?
      return value.declared_type if value.is_a?(Crystal::UninitializedVar)
      if value.is_a?(Crystal::Call) && value.name == "new" && (receiver = value.obj)
        return receiver if CheckStaticArrayConstants.static_array_type?(receiver) || receiver.is_a?(Crystal::Path)
      end
      nil
    end

    private def add_field(variable_name : String, field_type : Crystal::ASTNode) : Nil
      struct_name = @struct_names.last?
      return unless struct_name

      @facts.struct_fields[struct_name][variable_name] = field_type
    end
  end

  # Calls the block with each `@name = value` and `@name = uninitialized T`
  # in a method body.
  class InstanceAssignFinder < Crystal::Visitor
    def initialize(&@on_assign : String, Crystal::ASTNode ->)
    end

    def visit(node : Crystal::UninitializedVar) : Bool
      variable = node.var
      @on_assign.call(variable.name, node) if variable.is_a?(Crystal::InstanceVar)
      false
    end

    def visit(node : Crystal::Assign) : Bool
      target = node.target
      @on_assign.call(target.name, node.value) if target.is_a?(Crystal::InstanceVar)
      true
    end

    def visit(node : Crystal::ASTNode) : Bool
      true
    end
  end

  # The places string literals cover, so a marker inside one is not taken
  # for a comment.
  class StringSpans < Crystal::Visitor
    record Span, start_line : Int32, start_column : Int32, end_line : Int32, end_column : Int32

    getter list_of_spans = [] of Span

    def visit(node : Crystal::StringLiteral | Crystal::StringInterpolation) : Bool
      start_location = node.location
      end_location = node.end_location
      if start_location && end_location
        @list_of_spans << Span.new(start_location.line_number, start_location.column_number,
          end_location.line_number, end_location.column_number)
      end
      false
    end

    def visit(node : Crystal::ASTNode) : Bool
      true
    end

    # Whether the character at *line_number*, *column_number* (both from 1)
    # lies inside a string literal.
    def inside?(line_number : Int32, column_number : Int32) : Bool
      @list_of_spans.any? do |span|
        after_start = line_number > span.start_line ||
                      (line_number == span.start_line && column_number > span.start_column)
        before_end = line_number < span.end_line ||
                     (line_number == span.end_line && column_number < span.end_column)
        after_start && before_end
      end
    end
  end

  # Second pass: finds the values built by value.
  class ValueFinder < ScopedVisitor
    getter list_of_findings = [] of Finding

    def initialize(@facts : Facts, @source : SourceFile)
      @string_spans = StringSpans.new
      @source.tree.accept(@string_spans)
    end

    def visit(node : Crystal::ClassDef) : Bool
      within(node.name) { node.body.accept(self) }
      false
    end

    def visit(node : Crystal::ModuleDef) : Bool
      within(node.name) { node.body.accept(self) }
      false
    end

    def visit(node : Crystal::Def) : Bool
      if (return_type = node.return_type) && (bytes = @facts.static_array_bytes_of_type(return_type, @scope)) && bytes > LIMIT
        report(node, "#{qualified(node.name)} returns #{bytes} bytes of StaticArray by value")
      end
      false
    end

    def visit(node : Crystal::Assign) : Bool
      target = node.target
      name = if target.is_a?(Crystal::Path)
               qualified(target.names.join("::"))
             elsif target.is_a?(Crystal::ClassVar)
               qualified(target.name)
             end
      check_initializer(node, name, node.value, nil) if name
      false
    end

    # `@@name : T = value`
    def visit(node : Crystal::TypeDeclaration) : Bool
      variable = node.var
      if variable.is_a?(Crystal::ClassVar) && (value = node.value)
        check_initializer(node, qualified(variable.name), value, node.declared_type)
      end
      false
    end

    # `class_getter name : T = value`, `class_getter name : T { value }`
    # and `class_property name = value`.
    def visit(node : Crystal::Call) : Bool
      return true unless node.obj.nil? && CLASS_VARIABLE_MACROS.includes?(node.name)

      node.args.each do |argument|
        case argument
        when Crystal::TypeDeclaration
          variable = argument.var
          name = qualified("@@#{variable}")
          if value = argument.value
            check_initializer(node, name, value, argument.declared_type)
          elsif block = node.block
            check_initializer(node, name, block.body, argument.declared_type)
          end
        when Crystal::Assign
          check_initializer(node, qualified("@@#{argument.target}"), argument.value, nil)
        end
      end
      false
    end

    def visit(node : Crystal::VisibilityModifier) : Bool
      node.exp.accept(self)
      false
    end

    def visit(node : Crystal::ASTNode) : Bool
      true
    end

    private def check_initializer(node : Crystal::ASTNode, name : String, value : Crystal::ASTNode,
                                  declared_type : Crystal::ASTNode?) : Nil
      bytes = value_bytes(value, {} of String => Crystal::ASTNode)
      if bytes.nil? && declared_type && !value.is_a?(Crystal::UninitializedVar)
        bytes = @facts.static_array_bytes_of_type(declared_type, @scope)
      end
      if bytes && bytes > LIMIT
        report(node, "#{name} builds #{bytes} bytes of StaticArray by value")
      elsif (bytes = slice_literal_bytes(value)) && bytes > LIMIT
        report(node, "#{name} stores a Slice literal of #{bytes} bytes one element at a time")
      end
    end

    # The bytes of StaticArray the expression produces, or nil when it
    # produces none (or cannot be told from the source).
    def value_bytes(node : Crystal::ASTNode, assigns : Hash(String, Crystal::ASTNode)) : Int64?
      case node
      when Crystal::Expressions
        local_assigns = assigns.dup
        node.expressions.each do |expression|
          if expression.is_a?(Crystal::Assign) && (variable = expression.target).is_a?(Crystal::Var)
            local_assigns[variable.name] = expression.value
          end
        end
        last = node.expressions.last?
        last ? value_bytes(last, local_assigns) : nil
      when Crystal::Var
        if value = assigns[node.name]?
          remaining = assigns.dup
          remaining.delete(node.name)
          value_bytes(value, remaining)
        end
      when Crystal::If
        largest(value_bytes(node.then, assigns), value_bytes(node.else, assigns))
      when Crystal::Unless
        largest(value_bytes(node.then, assigns), value_bytes(node.else, assigns))
      when Crystal::Case
        list_of_bodies = node.whens.map(&.body)
        if otherwise = node.else
          list_of_bodies << otherwise
        end
        list_of_bodies.compact_map { |body| value_bytes(body, assigns) }.max?
      when Crystal::UninitializedVar
        nil
      when Crystal::TupleLiteral
        sum_of_bytes(node.elements.map { |element| value_bytes(element, assigns) })
      when Crystal::NamedTupleLiteral
        sum_of_bytes(node.entries.map { |entry| value_bytes(entry.value, assigns) })
      when Crystal::Call
        call_bytes(node)
      else
        nil
      end
    end

    # The total of the sizes that are known, or nil when none is.
    private def sum_of_bytes(list_of_bytes : Array(Int64?)) : Int64?
      list_of_known = list_of_bytes.compact
      list_of_known.empty? ? nil : list_of_known.sum
    end

    private def largest(first : Int64?, second : Int64?) : Int64?
      return second unless first
      return first unless second

      Math.max(first, second)
    end

    private def call_bytes(node : Crystal::Call) : Int64?
      receiver = node.obj
      if receiver && CheckStaticArrayConstants.static_array_type?(receiver) && node.name == "new"
        return @facts.bytes_of_type(receiver, @scope)
      end
      if receiver.is_a?(Crystal::Path) && receiver.names == ["StaticArray"] && node.name == "[]"
        return literal_bytes(node.args)
      end
      if receiver.is_a?(Crystal::Path) && node.name == "new" && @facts.struct_name(receiver, @scope)
        return @facts.struct_bytes(receiver, @scope)
      end
      if receiver.is_a?(Crystal::Generic) && node.name == "new" && (generic_name = receiver.name).is_a?(Crystal::Path) &&
         !CheckStaticArrayConstants.static_array_type?(receiver) && @facts.struct_name(generic_name, @scope)
        return @facts.struct_bytes(generic_name, @scope)
      end
      if found = method_return_type(node)
        return_type, method_scope = found
        bytes = @facts.static_array_bytes_of_type(return_type, method_scope)
        return bytes if bytes && bytes > 0
      end
      if block = node.block
        return value_bytes(block.body, {} of String => Crystal::ASTNode) if node.name.in?("tap", "begin")
      end
      nil
    end

    # The declared return type of the class method a call reaches, when
    # the receiver is absent, `self` or a type.
    private def method_return_type(node : Crystal::Call) : {Crystal::ASTNode, Array(String)}?
      receiver = node.obj
      if receiver.nil? || (receiver.is_a?(Crystal::Var) && receiver.name == "self")
        return @facts.return_type([] of String, node.name, @scope)
      end
      if receiver.is_a?(Crystal::Path)
        return @facts.return_type(receiver.names, node.name, @scope, receiver.global?)
      end
      nil
    end

    # The bytes of a `Bytes[...]`, `Slice[...]` or `Slice(T)[...]` literal.
    private def slice_literal_bytes(node : Crystal::ASTNode) : Int64?
      return nil unless node.is_a?(Crystal::Call) && node.name == "[]"

      receiver = node.obj
      if receiver.is_a?(Crystal::Path) && receiver.names.last == "Bytes"
        return node.args.size.to_i64
      end
      if receiver.is_a?(Crystal::Path) && receiver.names.last == "Slice"
        return literal_bytes(node.args)
      end
      if receiver.is_a?(Crystal::Generic) && receiver.name.to_s.lchop("::") == "Slice" && receiver.type_vars.size == 1
        element = @facts.bytes_of_type(receiver.type_vars[0], @scope) || 8_i64
        return node.args.size.to_i64 * element
      end
      nil
    end

    private def literal_bytes(list_of_elements : Array(Crystal::ASTNode)) : Int64?
      first = list_of_elements.first?
      return 0_i64 unless first

      list_of_elements.size.to_i64 * element_bytes(first)
    end

    private def element_bytes(node : Crystal::ASTNode) : Int64
      case node
      when Crystal::NumberLiteral then BYTES_OF_NUMBER_KIND[node.kind]?.try(&.to_i64) || 8_i64
      when Crystal::CharLiteral   then 4_i64
      when Crystal::BoolLiteral   then 1_i64
      when Crystal::TupleLiteral  then node.elements.sum { |element| element_bytes(element) }
      else                             8_i64
      end
    end

    # Whether line *line_number* holds the marker as a real comment (not
    # inside a string literal); with *comment_only*, the line must also hold
    # nothing but that comment.
    private def marker_comment_on?(line_number : Int32, comment_only : Bool) : Bool
      line = @source.lines[line_number - 1]? || ""
      if comment_only
        indent = line.size - line.lstrip.size
        return false unless line.lstrip.starts_with?('#')
        return false if @string_spans.inside?(line_number, indent + 1)
      end
      offset = 0
      while marker_index = line.index(MARKER, offset)
        return true unless @string_spans.inside?(line_number, marker_index + 1)
        offset = marker_index + 1
      end
      false
    end

    private def qualified(name : String) : String
      (@scope + [name]).join("::")
    end

    private def report(node : Crystal::ASTNode, message : String) : Nil
      location = node.location
      return unless location

      line_number = location.line_number
      return if marker_comment_on?(line_number, comment_only: false)
      return if line_number >= 2 && marker_comment_on?(line_number - 1, comment_only: true)

      @list_of_findings << Finding.new(@source.path, line_number, location.column_number, message)
    end
  end

  def self.list_of_files(list_of_roots : Array(String)) : Array(String)
    list_of_roots.flat_map do |root|
      File.file?(root) ? [root] : Dir.glob(File.join(root, "**", "*.cr")).sort
    end
  end

  def self.parse(path : String) : SourceFile?
    text = File.read(path)
    parser = Crystal::Parser.new(text)
    parser.filename = path
    SourceFile.new(path, text.lines, parser.parse)
  rescue error : Crystal::SyntaxException
    STDERR.puts "#{path}: not parsed (#{error.message})"
    nil
  end

  def self.run(list_of_roots : Array(String)) : Int32
    list_of_sources = list_of_files(list_of_roots).compact_map { |path| parse(path) }
    facts = Facts.new
    # Twice, so a constant or struct defined after its use is known.
    2.times { list_of_sources.each { |source| source.tree.accept(FactCollector.new(facts)) } }

    list_of_findings = list_of_sources.flat_map do |source|
      finder = ValueFinder.new(facts, source)
      source.tree.accept(finder)
      finder.list_of_findings
    end
    list_of_findings.each do |finding|
      puts "#{finding.path}:#{finding.line_number}:#{finding.column_number}: #{finding.message}"
    end
    noun = list_of_findings.size == 1 ? "table" : "tables"
    file_noun = list_of_sources.size == 1 ? "file" : "files"
    puts "#{list_of_findings.size} #{noun} over #{LIMIT} bytes filled one element at a time in #{list_of_sources.size} #{file_noun}"
    list_of_findings.empty? ? 0 : 1
  end
end

exit CheckStaticArrayConstants.run(ARGV.empty? ? ["src"] : ARGV)
