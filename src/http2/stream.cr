module Kemal::HTTP2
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
    property input : Input?
    property pending : Output?
    property progress = Kemal::HTTP2.now
    @sent = Channel(Nil).new(1)

    # Keep the counters and flags together to avoid padding every stream.
    @upload_credit = 0
    getter dispatch_state = DispatchState::Pending
    # Stays set when a started stream is rejected later.
    getter? dispatched = false
    property received_end = false
    property deferred = false
    @output_started = false
    @reset_queued = false
    # Published once before the final HEADERS event. The handler can still
    # read the request after flushing a response that cannot carry DATA.
    getter? keep_input = false

    def initialize(@id, @events : Channel(Event))
    end

    # :nodoc:
    def closed? : Bool
      @reset_queued || @sent.closed? || @events.closed?
    end

    def start_dispatch(*, receive_body : Bool = false, pool : Input::Pool? = nil) : Nil
      raise IO::Error.new("Stream is no longer pending") unless @dispatch_state.pending?
      @input = Input.new(@id, @events, pool) if receive_body && !@received_end
      @dispatch_state = DispatchState::Started
      @dispatched = true
    end

    # END_STREAM may arrive with the initial headers, data or trailers.
    def finish_input : Nil
      @received_end = true
      @input.try &.finish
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
      # Match borrowed names in place. Copy only bytes that outlive this
      # callback, reusing literals for the common method and scheme.
      case name
      when ":method".to_slice
        @method = value == "GET".to_slice ? "GET" : String.new(value)
      when ":path".to_slice
        @path = String.new(value)
      when ":scheme".to_slice
        @scheme = value == "https".to_slice ? "https" : String.new(value)
      when ":authority".to_slice
        @authority = String.new(value)
      else
        # HTTP::Headers treats "_" and "-" as the same character. A client
        # could forge a field that a proxy sets or libnghttp2 rejects.
        unless name[0]? == ':'.ord || name.includes?('_'.ord.to_u8)
          @headers.add(String.new(name), String.new(value))
        end
      end
      0
    end

    def submit(fields, final, *, interim = false, keep_input = false)
      check_open
      @keep_input = true if final && keep_input && @input
      enqueue(Headers.new(@id, fields, final, interim))
    rescue Channel::ClosedError
      raise StreamClosed.new("Connection closed")
    end

    # Retain the caller's slice only until libnghttp2 has copied it. A reset
    # closes the acknowledgement channel even if the peer's window is zero.
    def write(bytes : Bytes, final : Bool, fields = nil)
      check_open
      return if bytes.empty? && !final
      enqueue(Output.new(@id, bytes, final, fields))
      @sent.receive unless bytes.empty?
    rescue Channel::ClosedError
      raise StreamClosed.new("HTTP/2 stream closed")
    end

    def reset(code : UInt32 = LibKemalH2::INTERNAL_ERROR)
      # The writer can report a failed close before the same error
      # reaches the outer dispatch rescue. Queue the first reset only.
      return if closed?
      enqueue(Reset.new(@id, code))
      @reset_queued = true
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

    # Track at most the first window of reads before response DATA.
    # The session fiber owns both this counter and queue_output.
    def record_upload_credit(size : Int32) : Bool
      return false if @received_end || @output_started
      @upload_credit = Math.min(@upload_credit + size, Input::WINDOW)
      @upload_credit == Input::WINDOW
    end

    # The provider only needs a wakeup if it previously asked for data.
    # Install the slice first so a resumed read can consume it immediately.
    def queue_output(chunk : Output, &) : Nil
      @output_started = true
      # libnghttp2 has copied the fields. A copy of the event can stay
      # on the writer's stack while DATA waits for window credit.
      chunk.fields.try &.clear
      @pending = Output.new(@id, chunk.bytes, chunk.final)
      return unless @deferred
      @deferred = false
      yield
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

    # A stream can close while its writer is blocked behind other streams.
    # The single writer has consumed any previous acknowledgement and the
    # next one cannot arrive until the session has accepted this event.
    private def enqueue(event)
      select
      when @events.send(event)
      when @sent.receive?
        raise Channel::ClosedError.new
      end
    end

    private def check_open
      raise StreamClosed.new("HTTP/2 stream closed") if @reset_queued || @sent.closed?
    end
  end
end
