require "../spec_helper"

# Boundary specs for XML limits that no other spec file holds.
#
# The document value heap stores node values of at most 16 KiB in chunks of
# 262,144 bytes, at most Int32::MAX // 262,144 = 8,191 chunks (about 2 GiB),
# so a value's reference (chunk index and offset) fits in an Int32. Values
# of exactly 16 KiB pack 16 to a chunk: 8,191 * 16 = 131,056 of them fill
# the heap exactly. A value over 16 KiB takes its own allocation and counts
# its size toward the same ceiling of 8,191 * 262,144 = 2,147,221,504
# bytes, beside the chunks. The full-heap cases need about 2.2 GB of RAM
# and run with MICA_LARGE_SPECS=1, as the CI `spec` job sets it.

private HEAP_VALUE_BYTES  =  16_384
private HEAP_CHUNK_BYTES  = 262_144
private HEAP_MAX_CHUNKS   = Int32::MAX // HEAP_CHUNK_BYTES
private HEAP_FILL_VALUES  = HEAP_MAX_CHUNKS * (HEAP_CHUNK_BYTES // HEAP_VALUE_BYTES)
private HEAP_FULL_MESSAGE = "Document text exceeds 2 GiB"
private HEAP_MAX_BYTES    = HEAP_MAX_CHUNKS.to_i64 * HEAP_CHUNK_BYTES
# A value over 16 KiB the size of one chunk: 8,191 of them, or one chunk
# and 8,190 of them, reach the ceiling exactly.
private LARGE_VALUE_BYTES = HEAP_CHUNK_BYTES

# Returns a document with one root element, editable without a work limit.
private def editable_document : Mica::XML::Document
  document = Mica::XML.parse("<r/>")
  document.edit_budget = Mica::Core::WorkBudget.unlimited
  document
end

private def root_of(document : Mica::XML::Document) : Mica::XML::Node
  root = document.root
  raise "the document has no root element" unless root
  root
end

private def only_child_of(element : Mica::XML::Node) : Mica::XML::Node
  child = element.children.first?
  raise "the element has no child" unless child
  child
end

describe "Mica::XML::Document value heap boundaries" do
  context "at the boundary: a 1-byte value and a 0-byte value" do
    it_satisfies "MICA-LIMITS", "stores a 1-byte value in an empty heap, and a 0-byte value without using the heap" do
      document = editable_document
      document.stored_value_bytes.should eq(0)
      root = root_of(document)
      root.content = "a"
      document.stored_value_bytes.should eq(1)
      text = only_child_of(root)
      text.content = ""
      text.content.should eq("")
      document.stored_value_bytes.should eq(1)
    end
  end

  if ENV["MICA_LARGE_SPECS"]? == "1"
    context "at the boundary: a heap filled to its last byte" do
      it_satisfies "MICA-LIMITS", "stores 131,056 values of 16 KiB, which fill all 8,191 chunks exactly" do
        HEAP_MAX_CHUNKS.should eq(8_191)
        document = editable_document
        root = root_of(document)
        filler = "x" * HEAP_VALUE_BYTES
        root.content = filler
        text = only_child_of(root)
        (HEAP_FILL_VALUES - 1).times { text.content = filler }
        document.stored_value_bytes.should eq(HEAP_FILL_VALUES.to_i64 * HEAP_VALUE_BYTES)
        text.content.bytesize.should eq(HEAP_VALUE_BYTES)
      end
    end

    context "just past the boundary: one byte more than a full heap holds" do
      it_satisfies "MICA-LIMITS", "refuses a 1-byte value once the heap is full, leaves the document unchanged and still stores a 0-byte value" do
        document = editable_document
        root = root_of(document)
        filler = "x" * HEAP_VALUE_BYTES
        root.content = filler
        text = only_child_of(root)
        (HEAP_FILL_VALUES - 1).times { text.content = filler }
        full = document.stored_value_bytes

        # Through a text node (the value is replaced in place).
        error = expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { text.content = "y" }
        error.class.should eq(Mica::Error)
        text.content.should eq(filler)
        # Through an element (its children are replaced with one text node).
        error = expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { root.content = "y" }
        error.class.should eq(Mica::Error)
        only_child_of(root).content.should eq(filler)
        root.children.size.should eq(1)
        document.stored_value_bytes.should eq(full)
        # A 0-byte value takes no heap space, so it still fits.
        text.content = ""
        text.content.should eq("")
        document.stored_value_bytes.should eq(full)
      end
    end

    context "at the boundary: values over 16 KiB that reach the ceiling exactly" do
      it_satisfies "MICA-LIMITS", "stores one chunk and 8,190 values of 256 KiB, which reach 2,147,221,504 bytes exactly" do
        HEAP_MAX_BYTES.should eq(2_147_221_504)
        document = editable_document
        root = root_of(document)
        # One 16 KiB value takes a chunk of 262,144 bytes on the chunked path.
        root.content = "x" * HEAP_VALUE_BYTES
        text = only_child_of(root)
        large = "y" * LARGE_VALUE_BYTES
        (HEAP_MAX_CHUNKS - 1).times { text.content = large }
        document.stored_value_bytes.should eq(HEAP_VALUE_BYTES + (HEAP_MAX_CHUNKS - 1).to_i64 * LARGE_VALUE_BYTES)
        text.content.bytesize.should eq(LARGE_VALUE_BYTES)
        # The chunk still has room for a small value, which takes no new chunk.
        text.content = "z"
        text.content.should eq("z")
      end
    end

    context "just past the boundary: the value over 16 KiB that crosses the ceiling" do
      it_satisfies "MICA-LIMITS", "refuses the value that crosses the ceiling by one byte, leaves the document unchanged, and stores one that reaches it" do
        document = editable_document
        root = root_of(document)
        large = "y" * LARGE_VALUE_BYTES
        root.content = large
        text = only_child_of(root)
        (HEAP_MAX_CHUNKS - 2).times { text.content = large }
        before = document.stored_value_bytes
        before.should eq(HEAP_MAX_BYTES - LARGE_VALUE_BYTES)

        # One byte more than the room left, through a text node and an element.
        crossing = "z" * (LARGE_VALUE_BYTES + 1)
        error = expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { text.content = crossing }
        error.class.should eq(Mica::Error)
        error = expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { root.content = crossing }
        error.class.should eq(Mica::Error)
        only_child_of(root).content.should eq(large)
        root.children.size.should eq(1)
        document.stored_value_bytes.should eq(before)

        # Exactly the room left fits; then the smallest value over 16 KiB,
        # and a 1-byte value that needs a chunk, are each one step past.
        text.content = large
        document.stored_value_bytes.should eq(HEAP_MAX_BYTES)
        expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { text.content = "z" * (HEAP_VALUE_BYTES + 1) }
        expect_raises(Mica::Error, HEAP_FULL_MESSAGE) { text.content = "z" }
        text.content.should eq(large)
        document.stored_value_bytes.should eq(HEAP_MAX_BYTES)
        # A 0-byte value takes no heap space, so it still fits.
        text.content = ""
        text.content.should eq("")
      end
    end
  else
    pending "fills the value heap to its last byte and refuses one byte more (set MICA_LARGE_SPECS=1)"
  end
end
