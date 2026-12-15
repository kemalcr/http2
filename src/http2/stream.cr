module Kemal::HTTP2
  record Headers, id : Int32, fields : Array(Tuple(String, String)), final : Bool, interim : Bool = false
  record Output, id : Int32, bytes : Bytes, final : Bool
  record Consumed, id : Int32, size : Int32
  record Reset, id : Int32, code : UInt32 = LibKemalH2::INTERNAL_ERROR
  alias Event = Bytes | Headers | Output | Consumed | Reset | Nil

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

  class Stream
    # Owned by the session fiber. HTTP/2 wire state belongs to libnghttp2.
    # Rejection can also happen after dispatch when trailers exceed the limit.
    enum DispatchState
      Pending
      Started
      Rejected
    end

    getter id : Int32
    getter headers = HTTP::Headers.new
    property method = ""
    property path = ""
    property scheme = ""
    property authority : String?
    @field_bytes = 0_i64
    getter dispatch_state = DispatchState::Pending
    property input : Input?
    property received_end = false
    property deferred = false
    property pending : Output?
    property progress = Kemal::HTTP2.now
    @sent = Channel(Nil).new(1)

    def initialize(@id, @events : Channel(Event))
    end

    def start_dispatch : Nil
      raise IO::Error.new("Stream is no longer pending") unless @dispatch_state.pending?
      @dispatch_state = DispatchState::Started
    end

    # A reset is queued until the current batch of frames has been read.
    def reject
      @dispatch_state = DispatchState::Rejected
    end

    # Request headers and trailers share a budget. The slices are borrowed
    # from nghttp2 and are only valid for the duration of the callback.
    def receive_header(name : Bytes, value : Bytes, limit, &) : Int32
      return 0 if @dispatch_state.rejected?
      @field_bytes += name.size.to_i64 + value.size + 32
      if @field_bytes > limit
        reject
        # Select CANCEL before asking nghttp2 to stop callbacks for this
        # block. It still maintains the connection's HPACK state.
        yield LibKemalH2::CANCEL
        return LibKemalH2::TEMPORAL_CALLBACK_FAILURE
      end
      return 0 if @dispatch_state.started? # Trailers never overwrite request metadata.
      key = String.new(name)
      text = String.new(value)
      case key
      when ":method"    then @method = text
      when ":path"      then @path = text
      when ":scheme"    then @scheme = text
      when ":authority" then @authority = text
      else
        @headers.add(key, text) unless key.starts_with?(':')
      end
      0
    end

    # Published once before the final HEADERS event. The handler can still
    # read the request after flushing a response that cannot carry DATA.
    getter? keep_input = false

    def submit(fields, final, *, interim = false, keep_input = false)
      check_open
      @keep_input = true if final && keep_input && @input
      @events.send(Headers.new(@id, fields, final, interim))
    rescue Channel::ClosedError
      raise IO::Error.new("Connection closed")
    end

    # Retain the caller's slice only until libnghttp2 has copied it. A reset
    # closes the acknowledgement channel even if the peer's window is zero.
    def write(bytes : Bytes, final : Bool)
      check_open
      @events.send(Output.new(@id, bytes, final))
      @sent.receive unless bytes.empty?
    rescue Channel::ClosedError
      raise IO::Error.new("HTTP/2 stream closed")
    end

    def reset(code : UInt32 = LibKemalH2::INTERNAL_ERROR)
      @events.send(Reset.new(@id, code)) unless @sent.closed?
    rescue Channel::ClosedError
    end

    def done(code : UInt32? = nil)
      @pending = nil
      @sent.close
      # END_STREAM already finished the input. Preserve buffered bytes and
      # EOF on a normal close. An early response can reset with NO_ERROR.
      unless @received_end && code == LibKemalH2::NO_ERROR
        @input.try &.finish(cancelled: true)
      end
    end

    def provide(buffer, length, flags) : LibC::SSizeT
      unless chunk = @pending
        @deferred = true
        return LibC::SSizeT.new(LibKemalH2::DEFERRED)
      end
      n = Math.min(length.to_i, chunk.bytes.size)
      chunk.bytes.copy_to(buffer, n)
      if n == chunk.bytes.size
        @pending = nil
        flags.value |= LibKemalH2::EOF if chunk.final
        @sent.send(nil) unless chunk.bytes.empty?
      else
        @pending = Output.new(@id, chunk.bytes + n, chunk.final)
      end
      @progress = Kemal::HTTP2.now
      LibC::SSizeT.new(n)
    end

    private def check_open
      raise IO::Error.new("HTTP/2 stream closed") if @sent.closed?
    end
  end
end
