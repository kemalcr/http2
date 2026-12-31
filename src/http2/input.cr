module Kemal::HTTP2
  # The owner fiber never waits for application reads. The advertised stream
  # window bounds this ring. Only delivery to the app returns stream credit.
  class Input < IO
    WINDOW = 65_535

    # :nodoc:
    # Each listener retains at most 256 KiB per size class. Only Input
    # takes this lock while holding its own lock, never the reverse.
    class Pool
      private BYTES_PER_SIZE = 256 * 1024
      @lock = Lock.new
      @buffers = {16_384 => Array(Bytes).new, 32_768 => Array(Bytes).new, WINDOW => Array(Bytes).new}

      def take(size : Int32) : Bytes?
        return if size < 16_384
        @lock.synchronize { @buffers[size]?.try &.pop? }
      end

      def recycle(buffer : Bytes) : Nil
        return if buffer.size < 16_384
        # Clear the previous upload before another stream can take it.
        buffer.fill(0_u8)
        @lock.synchronize do
          if bucket = @buffers[buffer.size]?
            bucket << buffer if bucket.size < BYTES_PER_SIZE // buffer.size
          end
        end
      end

      def close : Nil
        @lock.synchronize { @buffers.clear }
      end
    end

    @lock = Lock.new
    @ready = Channel(Nil).new(1)
    @buffer = Bytes.empty
    @offset = 0
    @size = 0
    @credit = 0
    @done = false
    @cancelled = false

    def initialize(@id : Int32, @events : Channel(Event), @pool : Pool? = nil)
    end

    # Reference#dup shares the backing slice. Leave its lifetime to the
    # GC once either copy could still refer to it after the other closes.
    def dup
      @lock.synchronize do
        @pool = nil
        super
      end
    end

    # Do not reserve a full stream window for a pending or small upload.
    # On growth, put both halves of a wrapped queue back in read order.
    private def grow(required)
      # A short prefix can sit on an open stream for a long time. Skip
      # the small stage entirely when the first chunk already exceeds it.
      capacity = required <= 256 ? 256 : Math.max(4096, @buffer.size)
      while capacity < required
        capacity = Math.min(capacity * 2, WINDOW)
      end
      buffer = @pool.try(&.take(capacity)) || Bytes.new(capacity)
      first = Math.min(@size, @buffer.size - @offset)
      @buffer[@offset, first].copy_to(buffer)
      @buffer[0, @size - first].copy_to(buffer + first)
      @pool.try &.recycle(@buffer)
      @buffer = buffer
      @offset = 0
    end

    def push(bytes : Bytes)
      return if bytes.empty?
      @lock.synchronize do
        return if @done
        raise IO::Error.new("Request exceeded its window") if @size + bytes.size > WINDOW
        grow(@size + bytes.size) if @size + bytes.size > @buffer.size
        start = (@offset + @size) % @buffer.size
        n = Math.min(bytes.size, @buffer.size - start)
        bytes[0, n].copy_to(@buffer + start)
        (bytes + n).copy_to(@buffer)
        @size += bytes.size
        # A handler can close the body while the session is pushing a
        # chunk. Publish readiness before finish can close the channel.
        select
        when @ready.send(nil)
        else
        end
      end
    end

    def finish(cancelled = false)
      @lock.synchronize do
        @done = true
        @cancelled ||= cancelled
        release_buffer if @cancelled || @size.zero?
      end
      @ready.close
    end

    # Closing the request body abandons the remaining upload locally.
    # The handler can still send its response on the same stream.
    def close : Nil
      finish(cancelled: true)
    end

    def closed? : Bool
      @lock.synchronize { @cancelled }
    end

    # The handler may keep the request alive after finishing its upload.
    # Caller holds @lock and no more body bytes are expected.
    private def release_buffer
      @pool.try &.recycle(@buffer)
      @pool = nil
      @buffer = Bytes.empty
      @offset = @size = 0
    end

    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      loop do
        credit = 0
        count = @lock.synchronize do
          raise StreamClosed.new("Request cancelled") if @cancelled
          return 0 if @size == 0 && @done
          next 0 if @size == 0
          n = {slice.size, @size, @buffer.size - @offset}.min
          @buffer[@offset, n].copy_to(slice)
          @offset = (@offset + n) % @buffer.size
          @size -= n
          # After END_STREAM the peer no longer needs stream credit.
          # Deliver the remaining bytes without waiting on the event queue.
          if @done
            release_buffer if @size.zero?
            return n
          end
          @credit += n
          if @credit >= 16_384
            credit = @credit
            @credit = 0
          end
          n
        end
        return_credit(credit) if credit > 0
        return count if count > 0
        @ready.receive?
      end
    end

    # The queue may be full when the session receives the last frame.
    # A readiness signal only asks us to recheck the ring on the next
    # read. Closing the channel makes outstanding stream credit obsolete.
    private def return_credit(size)
      event = Consumed.new(@id, size)
      loop do
        select
        when @events.send(event)
          return
        when @ready.receive?
          next unless @ready.closed?
          raise StreamClosed.new("Request cancelled") if closed?
          return
        end
      end
    rescue Channel::ClosedError
      # A normal close preserves bytes already delivered to this read.
      raise StreamClosed.new("Connection closed") unless @lock.synchronize { @done && !@cancelled }
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("Request bodies are read only")
    end
  end
end
