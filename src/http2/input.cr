module Kemal::HTTP2
  # The owner fiber never waits for application reads. The advertised stream
  # window bounds this ring. Only delivery to the app returns stream credit.
  class Input < IO
    WINDOW = 65_535
    @lock = Lock.new
    @ready = Channel(Nil).new(1)
    @buffer = Bytes.empty
    @offset = 0
    @size = 0
    @credit = 0
    @done = false
    @cancelled = false

    def initialize(@id : Int32, @events : Channel(Event))
    end

    # Do not reserve a full stream window for a pending or small upload.
    # On growth, put both halves of a wrapped queue back in read order.
    private def grow(required)
      capacity = Math.max(4096, @buffer.size)
      while capacity < required
        capacity = Math.min(capacity * 2, WINDOW)
      end
      buffer = Bytes.new(capacity)
      first = Math.min(@size, @buffer.size - @offset)
      @buffer[@offset, first].copy_to(buffer)
      @buffer[0, @size - first].copy_to(buffer + first)
      @buffer = buffer
      @offset = 0
    end

    def push(bytes : Bytes)
      return if bytes.empty?
      @lock.synchronize do
        raise IO::Error.new("Request exceeded its window") if @size + bytes.size > WINDOW
        grow(@size + bytes.size) if @size + bytes.size > @buffer.size
        start = (@offset + @size) % @buffer.size
        n = Math.min(bytes.size, @buffer.size - start)
        bytes[0, n].copy_to(@buffer + start)
        (bytes + n).copy_to(@buffer)
        @size += bytes.size
      end
      select
      when @ready.send(nil)
      else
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

    # The handler may keep the request alive after finishing its upload.
    # Caller holds @lock and no more body bytes are expected.
    private def release_buffer
      @buffer = Bytes.empty
      @offset = @size = 0
    end

    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      loop do
        count = @lock.synchronize do
          raise IO::Error.new("Request cancelled") if @cancelled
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
          n
        end
        if count > 0
          @credit += count
          if @credit >= 16_384
            @events.send(Consumed.new(@id, @credit))
            @credit = 0
          end
          return count
        end
        @ready.receive?
      end
    rescue Channel::ClosedError
      raise IO::Error.new("Connection closed")
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("Request bodies are read only")
    end
  end
end
