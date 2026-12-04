# Finds tables of more than LIMIT bytes that a program fills one element
# at a time when it starts:
#
# - a constant or class variable whose initializer produces a `StaticArray`
#   (directly, through a `begin` block, through a method or inside a
#   struct), and a method whose declared return type is such a value;
# - a constant holding a `Bytes[...]` or `Slice[...]` literal.
#
# LLVM moves a `StaticArray` value one element at a time, and a `Slice`
# literal stores each element, so each of these puts a basic block of
# thousands of instructions into the constant's initializer (inlined into
# `main` in a release build) and costs seconds of instruction selection and
# kilobytes of code in every release build that reaches it. CRC32::TABLES
# (8 KiB) alone added about 5.5 s and 60 KB. Build a computed table into a
# `Slice` instead (`Slice(UInt32).new(2048, 0_u32)`), and write a literal
# table as read-only data (`Slice(UInt8).literal(...)`).
#
# ```console
# $ crystal run scripts/check_static_array_constants.cr -- src
# src/mica/deflate/checksum.cr:11:5: Deflate::CRC32::TABLES builds 8192 bytes of StaticArray by value
# 1 table over 1024 bytes filled one element at a time in 236 files
# ```
#
# A value under `{% ... %}` macro code is not evaluated. Sizes come from the
# source: element types are the numeric primitives (a pointer or reference
# counts 8 bytes), and an array length is a number literal or an integer
# constant. A line, or the line above it, holding the comment
# `# mica: static array by value` is passed over.
#
# Exits 1 when a value is found, 0 otherwise.
require "compiler/crystal/syntax"

module CheckStaticArrayConstants
  LIMIT  = 1024
  MARKER = "# mica: static array by value"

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

  # What the first pass learns from every file: integer constants, the
  # bytes each struct holds in StaticArray fields, and each method's
  # declared return type.
  class Facts
    getter integer_constants = {} of String => Int64
    # Bytes of StaticArray in each struct, by instance variable.
    getter struct_fields = {} of String => Hash(String, Int64)
    getter return_types = {} of String => Crystal::ASTNode

    def bytes_of_type(node : Crystal::ASTNode) : Int64?
      if node.is_a?(Crystal::Generic)
        name = node.name.to_s.lchop("::")
        if name == "StaticArray" && node.type_vars.size == 2
          element = bytes_of_type(node.type_vars[0]) || 8_i64
          length = integer_value(node.type_vars[1])
          return length ? element * length : nil
        end
        return 8_i64 if name == "Pointer"
        if name == "Tuple"
          return node.type_vars.sum { |type_var| bytes_of_type(type_var) || 8_i64 }
        end
        return nil
      end
      if node.is_a?(Crystal::Path)
        short_name = node.names.last
        if primitive = BYTES_OF_PRIMITIVE[short_name]?
          return primitive.to_i64
        end
        return struct_bytes(short_name)
      end
      nil
    end

    def struct_bytes(name : String) : Int64?
      struct_fields[name]?.try(&.values.sum)
    end

    def integer_value(node : Crystal::ASTNode) : Int64?
      if node.is_a?(Crystal::NumberLiteral)
        return node.value.gsub('_', "").to_i64?
      end
      if node.is_a?(Crystal::Path)
        return integer_constants[node.names.last]?
      end
      if node.is_a?(Crystal::Call) && (left = node.obj) && node.args.size == 1
        left_value = integer_value(left)
        right_value = integer_value(node.args[0])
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

  # First pass: collects the facts.
  class FactCollector < Crystal::Visitor
    def initialize(@facts : Facts)
      @struct_names = [] of String
    end

    def visit(node : Crystal::ClassDef) : Bool
      if node.struct?
        name = node.name.names.last
        @struct_names << name
        node.body.accept(self)
        @struct_names.pop
        return false
      end
      true
    end

    def visit(node : Crystal::TypeDeclaration) : Bool
      struct_name = @struct_names.last?
      variable = node.var
      if struct_name && variable.is_a?(Crystal::InstanceVar) && static_array?(node.declared_type)
        if bytes = @facts.bytes_of_type(node.declared_type)
          add_struct_field(struct_name, variable.name, bytes)
        end
      end
      false
    end

    def visit(node : Crystal::Assign) : Bool
      target = node.target
      if target.is_a?(Crystal::Path)
        if value = @facts.integer_value(node.value)
          @facts.integer_constants[target.names.last] = value
        end
      elsif target.is_a?(Crystal::InstanceVar) && (struct_name = @struct_names.last?)
        if bytes = static_array_bytes(node.value)
          add_struct_field(struct_name, target.name, bytes)
        end
      end
      false
    end

    # `@name = uninitialized T` in a struct body.
    def visit(node : Crystal::UninitializedVar) : Bool
      variable = node.var
      if (struct_name = @struct_names.last?) && variable.is_a?(Crystal::InstanceVar) && static_array?(node.declared_type)
        if bytes = @facts.bytes_of_type(node.declared_type)
          add_struct_field(struct_name, variable.name, bytes)
        end
      end
      false
    end

    def visit(node : Crystal::Def) : Bool
      if return_type = node.return_type
        @facts.return_types[node.name] = return_type
      end
      if struct_name = @struct_names.last?
        record_initialized_fields(struct_name, node) if node.name == "initialize"
      end
      false
    end

    def visit(node : Crystal::ASTNode) : Bool
      true
    end

    private def record_initialized_fields(struct_name : String, definition : Crystal::Def) : Nil
      definition.body.accept(InstanceAssignFinder.new do |name, value|
        if bytes = static_array_bytes(value)
          add_struct_field(struct_name, name, bytes)
        end
      end)
    end

    private def static_array_bytes(value : Crystal::ASTNode) : Int64?
      if value.is_a?(Crystal::UninitializedVar)
        return static_array?(value.declared_type) ? @facts.bytes_of_type(value.declared_type) : nil
      end
      if value.is_a?(Crystal::Call) && value.name == "new" && (receiver = value.obj) && static_array?(receiver)
        return @facts.bytes_of_type(receiver)
      end
      nil
    end

    private def static_array?(node : Crystal::ASTNode) : Bool
      node.is_a?(Crystal::Generic) && node.name.to_s.lchop("::") == "StaticArray"
    end

    private def add_struct_field(struct_name : String, variable_name : String, bytes : Int64) : Nil
      fields = @facts.struct_fields[struct_name] ||= {} of String => Int64
      fields[variable_name] = bytes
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

  # Second pass: finds the values built by value.
  class ValueFinder < Crystal::Visitor
    getter list_of_findings = [] of Finding

    def initialize(@facts : Facts, @source : SourceFile)
      @scope = [] of String
    end

    def visit(node : Crystal::ClassDef) : Bool
      within(node.name.names.last) { node.body.accept(self) }
      false
    end

    def visit(node : Crystal::ModuleDef) : Bool
      within(node.name.names.last) { node.body.accept(self) }
      false
    end

    def visit(node : Crystal::Def) : Bool
      if (return_type = node.return_type) && (bytes = @facts.bytes_of_type(return_type)) && bytes > LIMIT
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
      if name && (bytes = value_bytes(node.value, {} of String => Crystal::ASTNode)) && bytes > LIMIT
        report(node, "#{name} builds #{bytes} bytes of StaticArray by value")
      elsif name && (bytes = slice_literal_bytes(node.value)) && bytes > LIMIT
        report(node, "#{name} stores a Slice literal of #{bytes} bytes one element at a time")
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
      when Crystal::UninitializedVar
        nil
      when Crystal::Call
        call_bytes(node)
      else
        nil
      end
    end

    private def call_bytes(node : Crystal::Call) : Int64?
      receiver = node.obj
      if receiver.is_a?(Crystal::Generic) && receiver.name.to_s.lchop("::") == "StaticArray" && node.name == "new"
        return @facts.bytes_of_type(receiver)
      end
      if receiver.is_a?(Crystal::Path) && receiver.names.last == "StaticArray" && node.name == "[]"
        return literal_bytes(node.args)
      end
      if receiver.is_a?(Crystal::Path) && node.name == "new"
        return @facts.struct_bytes(receiver.names.last)
      end
      if return_type = @facts.return_types[node.name]?
        bytes = @facts.bytes_of_type(return_type)
        return bytes if bytes && bytes > 0
      end
      if block = node.block
        return value_bytes(block.body, {} of String => Crystal::ASTNode) if node.name.in?("tap", "begin")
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
        element = @facts.bytes_of_type(receiver.type_vars[0]) || 8_i64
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

    private def within(name : String, &) : Nil
      @scope << name
      yield
      @scope.pop
    end

    private def qualified(name : String) : String
      (@scope + [name]).join("::")
    end

    private def report(node : Crystal::ASTNode, message : String) : Nil
      location = node.location
      return unless location

      line_number = location.line_number
      this_line = @source.lines[line_number - 1]? || ""
      line_above = line_number >= 2 ? @source.lines[line_number - 2] : ""
      return if this_line.includes?(MARKER) || line_above.includes?(MARKER)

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
