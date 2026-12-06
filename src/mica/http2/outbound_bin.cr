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
  # Safe to share across fibers and threads. The bin is process-wide,
  # behind one Mutex: under `-Dpreview_mt` every header block and every
  # flush takes that lock twice, from every thread. That is cheap next to
  # a socket write while connections are few per thread; a server with
  # many threads that finds the lock contended would key the bin per
  # thread instead, as h2o does.
  class OutboundBin
    # Idle buffers kept for reuse.
    MAX_IDLE_BUFFERS = 64

    # The bin every connection uses.
    INSTANCE = new

    @lock = Mutex.new
    @list_of_idle_buffers = [] of IO::Memory

    # Returns an empty buffer: an idle one when the bin holds one.
    def take : IO::Memory
      @lock.synchronize { @list_of_idle_buffers.pop? } || IO::Memory.new
    end

    # Takes back *buffer*, which must no longer be used, clearing it; keeps
    # it only when it is small enough and the bin has room.
    def give_back(buffer : IO::Memory) : Nil
      return if buffer.@capacity > Connection::RETAINED_BUFFER_BYTESIZE
      buffer.clear
      @lock.synchronize do
        @list_of_idle_buffers << buffer if @list_of_idle_buffers.size < MAX_IDLE_BUFFERS
      end
    end

    # :nodoc:
    #
    # Returns how many idle buffers the bin holds (for specs).
    def count_of_idle_buffers : Int32
      @lock.synchronize { @list_of_idle_buffers.size }
    end
  end
end
