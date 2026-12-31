module Kemal::HTTP2
  # :nodoc:
  # Upload rings and response buffers share the same listener budget.
  # Callers can hold an input lock. Never call back into them under this lock.
  class BufferPool
    private BYTES_PER_SIZE = 256 * 1024
    @lock = Lock.new
    @buffers = {16_384 => Array(Bytes).new, 32_768 => Array(Bytes).new, Input::WINDOW => Array(Bytes).new}

    def take(size : Int32) : Bytes?
      return if size < 16_384
      @lock.synchronize { @buffers[size]?.try &.pop? }
    end

    def recycle(buffer : Bytes) : Nil
      return if buffer.size < 16_384
      # Clear the bytes before another reader or writer can take them.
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
end
