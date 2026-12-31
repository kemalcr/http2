module Kemal::HTTP2
  # The session and its stream map are confined to run's fiber. All native
  # callbacks finish synchronously. Only events cross the application boundary.
  class Session
    @native = Pointer(Void).null
    @streams = {} of Int32 => Stream
    # A stream may close while its application fiber is still running.
    # Only the session admits work. Workers release their own slots.
    @handlers = Atomic(Int32).new(0)
    @events = Channel(Event).new(16)
    # The reader can fill one buffer while the session processes the
    # other. Each SocketInput removes one slot until its callbacks finish.
    private READ_SLOTS = 2
    @read_buffers = Channel(Bytes).new(READ_SLOTS)
    @stop = Channel(Nil).new
    @abort = Channel(Nil).new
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
      tick = Kemal::HTTP2.now + 1.second
      stop = @stop
      loop do
        if Kemal::HTTP2.now >= tick
          expire
          tick = Kemal::HTTP2.now + 1.second
        end
        if @draining && @streams.empty?
          finish_peer_drain if @peer_goaway
          break
        end
        break if LibKemalH2.want_read(@native) == 0 && LibKemalH2.want_write(@native) == 0

        select
        when event = @events.receive
          break if event.is_a?(SocketEOF)
          handle(event)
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

    private def read_socket
      raw = @transport.raw
      # Grow each slot lazily after a full read. A short exchange can
      # stay at 4 KiB even when it spans several TLS records.
      capacity = 4096
      READ_SLOTS.times { @read_buffers.send(Bytes.empty) }
      loop do
        buffer = @read_buffers.receive
        buffer = Bytes.new(capacity) if buffer.size < capacity
        n = raw.read(buffer)
        break if n == 0
        @events.send(SocketInput.new(buffer, n))
        capacity = 16_384 if n == capacity
      end
    rescue IO::Error | Channel::ClosedError
    ensure
      begin
        @events.send(SocketEOF.new)
      rescue Channel::ClosedError
      end
    end

    private def receive_input(event : SocketInput, &)
      @transport.receive(event) { |bytes| yield bytes }
      # All borrowed plaintext has been consumed or copied by now.
      # Returning the slot taken by this event always has room.
      @read_buffers.send(event.buffer)
    end

    private def handle(event)
      case event
      when SocketInput
        now = Kemal::HTTP2.now
        receive_input(event) do |bytes|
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
        return unless stream = @streams[event.id]?
        stream.progress = Kemal::HTTP2.now
        respond(event)
      when Output
        queue_output(event)
      when Consumed
        return unless @streams.has_key?(event.id)
        check LibKemalH2.consume_stream(@native, event.id, event.size)
      when Reset
        reset(event.id, event.code) if @streams.has_key?(event.id)
      end
    end
  end
end

require "./session/*"
