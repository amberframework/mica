module Mica::HTTP2
  # Outbound buffers that connections share. A connection takes one when it
  # queues its first frame after a write and gives it back once its bytes
  # were taken (see `Connection#data_to_send`), so an idle connection holds
  # no outbound buffer, as h2o's per-thread recycle bins and Go's pooled
  # frame writers do. Only buffers of at most
  # `Connection::RETAINED_BUFFER_BYTESIZE` are kept, at most
  # `MAX_IDLE_BUFFERS` of them; larger ones and the rest go to the
  # collector.
  #
  # Safe to share across fibers and threads, with no lock: each idle buffer
  # sits in a slot of its own, which a take empties with one atomic swap
  # and a give-back fills with one compare-and-set. Neither depends on
  # anything read before it but the slot's own value, so no buffer is ever
  # handed out twice.
  #
  # Both look from the first slot up. A buffer given back therefore lies
  # where the next take looks first, and a server that has few buffers out
  # at once finds its slot in a step or two. The longest search (a take
  # while none is idle, a give-back while the bin is full) reads
  # `MAX_IDLE_BUFFERS` slots.
  class OutboundBin
    # Idle buffers kept for reuse.
    MAX_IDLE_BUFFERS = 64

    # The bin every connection uses.
    INSTANCE = new

    @list_of_slots : Array(Slot)

    # Crystal 1.19 does not find `Slot` from the block of an instance
    # variable's initializer, so the slots are made here.
    def initialize
      @list_of_slots = Array(Slot).new(MAX_IDLE_BUFFERS) { Slot.new }
    end

    # Returns an empty buffer: an idle one when the bin holds one.
    def take : IO::Memory
      @list_of_slots.each do |slot|
        if buffer = slot.take?
          return buffer
        end
      end
      IO::Memory.new
    end

    # Takes back *buffer*, which must no longer be used, clearing it; keeps
    # it only when it is small enough and the bin has room.
    def give_back(buffer : IO::Memory) : Nil
      return if buffer.@capacity > Connection::RETAINED_BUFFER_BYTESIZE
      # Cleared before another thread can take it.
      buffer.clear
      @list_of_slots.each { |slot| return if slot.keep?(buffer) }
    end

    # :nodoc:
    #
    # Returns how many idle buffers the bin holds (for specs).
    def count_of_idle_buffers : Int32
      @list_of_slots.count(&.filled?)
    end

    # One idle buffer's place in the bin, nil while empty.
    private class Slot
      @buffer = Atomic(IO::Memory?).new(nil)

      # Empties the slot and returns the buffer it held, or nil when it was
      # empty. The plain read first keeps a search past empty slots cheap.
      def take? : IO::Memory?
        return nil if @buffer.get(:relaxed).nil?
        @buffer.swap(nil, :acquire)
      end

      # Puts *buffer* in the slot when it is empty; returns whether it did.
      def keep?(buffer : IO::Memory) : Bool
        return false unless @buffer.get(:relaxed).nil?
        _, has_kept = @buffer.compare_and_set(nil, buffer, :release, :relaxed)
        has_kept
      end

      # Returns whether the slot holds a buffer.
      def filled? : Bool
        !@buffer.get(:relaxed).nil?
      end
    end
  end
end
