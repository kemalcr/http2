module Kemal::HTTP2
  # The session and its stream map are confined to run's fiber. All native
  # callbacks finish synchronously. Only events cross the application boundary.
  class Session
    private MULTIPLEXED_WINDOW = 256 * 1024

    @native = Pointer(Void).null
    @streams = {} of Int32 => Stream
    # A stream may close while its application fiber is still running.
    # Only the session admits work. Workers release their own slots.
    @handlers = Atomic(Int32).new(0)
    @events = Channel(Event).new(16)
    # Each SocketInput removes a slot until all its callbacks finish.
    @read_buffers = Channel(Bytes).new(2)
    @stop = Channel(Nil).new
    @abort = Channel(Nil).new
    @check_handler_backlog = false
    @expanded_window = false
    @draining = false
    @peer_goaway = false
    @last_id = 0
    @last_reset_id = 0
    @input = FrameInput.new
    @fragment_id : Int32?
    @sequenced = true # The initial frame must be SETTINGS.
    # Start of an unfinished header block and of the current idle period.
    @header_since : Instant?
    @activity = Kemal::HTTP2.now
    @transport : Transport
    @fatal : Exception?

    def initialize(@server : Server, @socket : OpenSSL::SSL::Socket::Server, @client : Server::Client? = nil)
      @transport = Transport.new(@socket)
    end

    def run
      setup
      spawn read_socket
      flush
      tick = @activity + check_interval
      stop = @stop
      loop do
        tick = expire if Kemal::HTTP2.now >= tick
        if @draining && @streams.empty?
          finish_peer_drain if @peer_goaway
          break
        end
        break if LibKemalH2.want_read(@native) == 0 && LibKemalH2.want_write(@native) == 0

        select
        when event = @events.receive
          break unless handle_ready(event, tick)
        when @abort.receive?
          break
        when stop.receive?
          stop = Channel(Nil).new
          drain
        when timeout(Math.max(tick - Kemal::HTTP2.now, 0.seconds))
          next
        end
        flush
      end
    ensure
      @read_buffers.close # Wake a reader waiting for a buffer.
      @events.close
      # A retained request body can keep this channel alive. Drop queued
      # buffers before releasing writers, without processing their events.
      while @events.receive?
      end
      @streams.each_value do |stream|
        @server.record_stream_close(nil)
        stream.done
      end
      @streams.clear
      LibKemalH2.free(@native) unless @native.null?
    end

    private def small_response?(event) : Bool
      event.is_a?(Output) && event.final && !event.fields.nil? && event.bytes.size <= 128
    end

    # Share one TLS flush across at most eight ready buffered responses.
    # Serialize each first so DATA copies, acknowledgements and stream
    # closures keep their order. Never wait for another response.
    private def handle_ready(event : Event, tick : Instant) : Bool
      if @streams.size > 1 && small_response?(event) && !@draining
        7.times do
          return false unless handle(event)
          write_frames
          return true if @streams.empty? || @abort.closed? || @stop.closed?
          return true if Kemal::HTTP2.now >= tick || LibKemalH2.want_read(@native) == 0
          select
          when ready = @events.receive
            event = ready
          else
            return true
          end
          unless small_response?(event)
            # Publish earlier responses before input, EOF or an explicit flush.
            @socket.flush
            break
          end
        end
      end
      handle(event)
    end

    private def read_socket(raw = @transport.raw, keep_large = 10.seconds)
      # Keep a single buffer for short exchanges. After a full read,
      # let the reader fill a second buffer while the session works.
      large_until = nil
      @read_buffers.send(Bytes.empty)
      loop do
        break unless buffer = @read_buffers.receive?
        capacity = large_until ? 16_384 : 4096
        buffer = Bytes.new(capacity) unless buffer.size == capacity
        n = raw.read(buffer)
        break if n == 0
        @events.send(SocketInput.new(buffer, n))
        if n >= 4096
          @read_buffers.send(Bytes.empty) unless large_until
          large_until = Kemal::HTTP2.now + keep_large
        elsif large_until && Kemal::HTTP2.now >= large_until
          # Traffic has returned to short reads. Retire one of the two
          # slots only once the session has finished using it. The next
          # iteration waits for the other before switching back to 4 KiB.
          break unless @read_buffers.receive?
          large_until = nil
        end
      end
    rescue IO::Error | Channel::ClosedError
    ensure
      begin
        @events.send(SocketEOF.new) unless @events.closed?
      rescue Channel::ClosedError
      end
    end

    private def receive_input(event : SocketInput, &) : Bool
      return false unless @transport.receive?(event) { |bytes| yield bytes }
      # All borrowed plaintext has been consumed or copied by now.
      # Returning the slot taken by this event always has room.
      @read_buffers.send(event.buffer)
      true
    end

    # A busy owner can keep receiving requests while acknowledged
    # writers are still runnable. Give them one turn before parsing more
    # input, without waiting for application cleanup or releasing slots.
    private def take_handler_yield? : Bool
      return false unless @check_handler_backlog
      @check_handler_backlog = false
      @handlers.get > @streams.size
    end

    # Both TCP EOF and TLS close_notify end the owner loop before a flush.
    private def handle(event) : Bool
      case event
      when SocketEOF
        return false
      when SocketInput
        Fiber.yield if take_handler_yield?
        now = Kemal::HTTP2.now
        return receive_input(event) do |bytes|
          @input.feed(bytes) do |part, payload_size|
            next if payload_size && handled_control?(part, payload_size)
            if (id = @fragment_id) && (stream = @streams[id]?)
              stream.progress = now
            end
            n = LibKemalH2.receive(@native, part, part.size)
            check(n)
            raise IO::Error.new("Incomplete input processing") if n != part.size
            @header_since = nil unless @sequenced || @input.fragmented?
          end
        end
      when Headers
        return true unless stream = @streams[event.id]?
        stream.progress = Kemal::HTTP2.now
        respond(event)
      when Output
        queue_output(event)
      when Consumed
        return true unless stream = @streams[event.id]?
        # Allow more bytes in flight for sustained uploads. Keep the
        # smaller window when handlers already stream responses back.
        if !@expanded_window && @streams.size > 1 && stream.record_upload_credit(event.size)
          check LibKemalH2.set_local_window_size(@native, 0, 0, MULTIPLEXED_WINDOW)
          @expanded_window = true
        end
        check LibKemalH2.consume_stream(@native, event.id, event.size)
      when Reset
        reset(event.id, event.code) if @streams.has_key?(event.id)
      end
      true
    end
  end
end

require "./session/*"
