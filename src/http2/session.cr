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
    @stop = Channel(Nil).new
    @abort = Channel(Nil).new
    @draining = false
    @peer_goaway = false
    @last_id = 0
    @last_reset_id = 0
    @input = FrameInput.new
    @sequenced = true # The initial frame must be SETTINGS.
    @activity = Kemal::HTTP2.now
    @transport : Transport
    @fatal : Exception?

    def initialize(@server : Server, @socket : OpenSSL::SSL::Socket::Server)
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
          break unless event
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
      @events.close
      @streams.each_value do |stream|
        @server.record_stream_close(nil)
        stream.done
      end
      @streams.clear
      LibKemalH2.free(@native) unless @native.null?
    end

    private def read_socket
      raw = @transport.raw
      # Each queued slice retains its backing buffer. Keep short exchanges
      # small and switch to full-sized reads once this connection fills one.
      capacity = 4096
      loop do
        buffer = Bytes.new(capacity)
        n = raw.read(buffer)
        break if n == 0
        @events.send(buffer[0, n])
        capacity = 16_384 if n == capacity
      end
    rescue IO::Error | Channel::ClosedError
    ensure
      begin
        @events.send(nil)
      rescue Channel::ClosedError
      end
    end

    private def handle(event)
      case event
      when Bytes
        @activity = Kemal::HTTP2.now
        @transport.receive(event) do |bytes|
          @input.feed(bytes) do |part, payload_size|
            next if payload_size && handled_control?(part, payload_size)
            n = LibKemalH2.receive(@native, part, part.size)
            check(n)
            raise IO::Error.new("Incomplete input processing") if n != part.size
          end
        end
      when Headers
        return unless stream = @streams[event.id]?
        stream.progress = Kemal::HTTP2.now
        respond(event)
      when Output
        return unless stream = @streams[event.id]?
        # With no credit nghttp2 won't poll the DATA provider, even for
        # an empty EOF. All prior writes were acknowledged, so an empty
        # trailing HEADERS block can end the stream without a window update.
        if event.final && event.bytes.empty? &&
           (LibKemalH2.remote_window(@native, event.id) == 0 || LibKemalH2.connection_window(@native) == 0)
          check LibKemalH2.submit_headers(@native, LibKemalH2::END_STREAM, event.id, nil, nil, 0, nil)
          return
        end
        stream.pending = event
        if stream.deferred
          stream.deferred = false
          check LibKemalH2.resume(@native, event.id)
        end
      when Consumed
        return unless @streams.has_key?(event.id)
        check LibKemalH2.consume_stream(@native, event.id, event.size)
      when Reset
        reset(event.id, LibKemalH2::INTERNAL_ERROR) if @streams.has_key?(event.id)
      end
    end

    private def respond(event : Headers)
      # Both submission APIs copy the field bytes before returning.
      fields = event.fields.map do |name, value|
        LibKemalH2::Field.new(name: name.to_unsafe, namelen: name.bytesize,
          value: value.to_unsafe, valuelen: value.bytesize,
          flags: (name == "set-cookie" ? 1_u8 : 0_u8))
      end
      # An informational HEADERS block has no DATA provider and must leave
      # the stream available for further hints and the final response.
      if event.interim
        check LibKemalH2.submit_headers(@native, 0, event.id, nil, fields.to_unsafe, fields.size, nil)
        return
      end
      provider = LibKemalH2::Provider.new(read: ->Session.read_callback(Void*, Int32, UInt8*, LibC::SizeT, UInt32*, Void*, Void*))
      check LibKemalH2.respond(@native, event.id, fields.to_unsafe, fields.size,
        event.final ? Pointer(LibKemalH2::Provider).null : pointerof(provider))
    end

    private def flush
      loop do
        count = LibKemalH2.send(@native, out bytes)
        check(count)
        break if count == 0
        @socket.write(Bytes.new(bytes, count.to_i))
      end
      @socket.flush
    end

    private def reset(id, code)
      check LibKemalH2.reset(@native, 0, id, code)
      @server.record_refusal if code == LibKemalH2::REFUSED_STREAM
    end
  end
end

require "./session/*"
