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

    def stop
      @stop.close
    end

    def force_close
      @abort.close
      @transport.raw.close
    rescue IO::Error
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
      @streams.each_value(&.done)
      @streams.clear
      LibKemalH2.free(@native) unless @native.null?
    end

    # After both GOAWAYs, libnghttp2 no longer wants input. Let the reader
    # collect in-flight TLS records so closing with unread bytes doesn't
    # turn a successful drain into a TCP reset. Never extend server shutdown.
    private def finish_peer_drain
      deadline = Kemal::HTTP2.now + 100.milliseconds
      loop do
        remaining = deadline - Kemal::HTTP2.now
        break if remaining <= Time::Span.zero
        select
        when @stop.receive?
          break
        when event = @events.receive
          break unless event
          @transport.receive(event) { } if event.is_a?(Bytes)
        when timeout(remaining)
          break
        end
      end
    rescue IO::EOFError
      # The peer completed its TLS shutdown.
    end

    private def read_socket
      raw = @transport.raw
      loop do
        buffer = Bytes.new(16_384)
        n = raw.read(buffer)
        break if n == 0
        @events.send(buffer[0, n])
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

    private def drain
      return if @draining
      @draining = true
      check LibKemalH2.goaway(@native, 0, @last_id, LibKemalH2::NO_ERROR, nil, 0)
    end

    private def expire
      now = Kemal::HTTP2.now
      if @streams.empty? && now - @activity >= @server.idle_timeout
        drain
      end
      @streams.each_value do |stream|
        if now - stream.progress >= @server.stream_timeout
          reset(stream.id, LibKemalH2::CANCEL)
        end
      end
      flush
    end

    private def reset(id, code)
      check LibKemalH2.reset(@native, 0, id, code)
    end

    private def check(value)
      if error = @fatal
        raise error
      end
      raise IO::Error.new(String.new(LibKemalH2.strerror(value.to_i))) if value < 0
    end

    # Exceptions must not cross the C callback boundary.
    def callback(&) : Int32
      yield
      0
    rescue ex
      callback_failure(ex)
    end

    private def callback_failure(ex)
      @fatal = ex
      LibKemalH2::CALLBACK_ERROR
    end

    def self.read_callback(session : Void*, id : Int32, buffer : UInt8*, size : LibC::SizeT,
                           flags : UInt32*, source : Void*, user : Void*) : LibC::SSizeT
      owner = Box(Session).unbox(user)
      owner.provide(id, buffer, size, flags)
    end

    def provide(id, buffer, size, flags)
      @streams[id].provide(buffer, size, flags)
    rescue ex
      @fatal = ex
      LibC::SSizeT.new(LibKemalH2::CALLBACK_ERROR)
    end

    private def setup
      cb = Pointer(Void).null
      opt = Pointer(Void).null
      begin
        check LibKemalH2.callbacks_new(pointerof(cb))
        check LibKemalH2.options_new(pointerof(opt))
        LibKemalH2.manual_flow(opt, 1)
        LibKemalH2.on_header(cb, ->(_s, frame, name, n, value, v, _flags, user) {
          owner = Box(Session).unbox(user)
          owner.header(frame.value.id, name, n, value, v)
        })
        LibKemalH2.on_frame(cb, ->(_s, frame, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.frame(frame.value) }
        })
        LibKemalH2.on_sent(cb, ->(_s, frame, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.sent(frame.value) }
        })
        LibKemalH2.on_data(cb, ->(_s, _flags, id, data, n, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.data(id, Bytes.new(data, n.to_i)) }
        })
        LibKemalH2.on_close(cb, ->(_s, id, _code, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.closed(id) }
        })
        check LibKemalH2.server_new(pointerof(@native), cb, Box.box(self), opt)
        settings = [
          LibKemalH2::Setting.new(id: 3, value: @server.max_streams.to_u32),
          LibKemalH2::Setting.new(id: 6, value: @server.max_headers_size.to_u32),
        ]
        check LibKemalH2.settings(@native, 0, settings.to_unsafe, settings.size)
      ensure
        LibKemalH2.callbacks_free(cb) unless cb.null?
        LibKemalH2.options_free(opt) unless opt.null?
      end
    end

    private def identifier(bytes)
      (IO::ByteFormat::BigEndian.decode(UInt32, bytes) & 0x7fff_ffff_u32).to_i
    end

    # Leave preface and continuation ordering to libnghttp2. Only consume a
    # complete control frame locally when a stream reset replaces it.
    private def handled_control?(bytes, payload_size) : Bool
      kind = bytes[3]
      sequenced = @sequenced
      @sequenced = kind.in?(LibKemalH2::HEADERS, LibKemalH2::CONTINUATION) && !bytes[4].bits_set?(LibKemalH2::END_HEADERS)
      return false if sequenced

      id = identifier(bytes + 5)
      case kind
      when LibKemalH2::WINDOW_UPDATE
        # libnghttp2 can escalate a stream overflow to a connection error.
        # Keep unrelated streams alive by applying §6.9.1 before submission.
        if payload_size == 4 && @streams.has_key?(id)
          increment = identifier(bytes + 9)
          if LibKemalH2.remote_window(@native, id) > Int32::MAX - increment
            reset(id, LibKemalH2::FLOW_CONTROL_ERROR)
            return true
          end
        end
      when LibKemalH2::PRIORITY
        if payload_size == 5 && (id.zero? || identifier(bytes + 9) == id)
          if @streams.has_key?(id)
            reset(id, LibKemalH2::PROTOCOL_ERROR)
            return true
          end
          check LibKemalH2.terminate(@native, LibKemalH2::PROTOCOL_ERROR)
        end
      when LibKemalH2::HEADERS, LibKemalH2::DATA
        # A trailer may race an outbound reset (§5.1). Defer uncertain IDs
        # to the library without keeping an unbounded set of past streams.
        if id <= @last_id && id > @last_reset_id && !@streams.has_key?(id)
          code = kind == LibKemalH2::DATA || id == @last_id ? LibKemalH2::STREAM_CLOSED : LibKemalH2::PROTOCOL_ERROR
          check LibKemalH2.terminate(@native, code)
        end
      end
      false
    end

    def header(id, name, n, value, v) : Int32
      stream = @streams[id] ||= Stream.new(id, @events)
      stream.receive_header(Bytes.new(name, n.to_i), Bytes.new(value, v.to_i), @server.max_headers_size) do |code|
        reset(id, code)
      end
    rescue ex
      callback_failure(ex)
    end

    def frame(frame)
      if frame.kind == LibKemalH2::GOAWAY
        @peer_goaway = true
        drain
        return
      end
      return unless frame.kind.in?(LibKemalH2::HEADERS, LibKemalH2::DATA)
      return unless stream = @streams[frame.id]?
      return if stream.rejected
      stream.progress = Kemal::HTTP2.now
      if frame.flags.bits_set?(LibKemalH2::END_STREAM)
        stream.received_end = true
        stream.input.try &.finish
      end
      return if stream.started
      limit = @server.max_streams
      if @draining || @stop.closed? || @streams.size > limit || @handlers.get >= limit
        stream.reject
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      unless Request.authority_matches?(stream)
        stream.reject
        reset(stream.id, LibKemalH2::PROTOCOL_ERROR)
        return
      end
      expectation = stream.headers["expect"]?
      if expectation && expectation.downcase != "100-continue"
        @last_id = stream.id
        stream.started = true
        respond(Headers.new(stream.id, [{":status", "417"}], true))
        return
      end
      # Admit before sending 100 Continue or starting any application work.
      unless @server.reserve_handler
        stream.reject
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      start_handler(stream, expectation)
    end

    private def start_handler(stream, expectation)
      @last_id = stream.id
      stream.started = true
      @handlers.add(1)
      if expectation && !stream.received_end
        respond(Headers.new(stream.id, [{":status", "100"}], final: false, interim: true))
      end
      stream.input = Input.new(stream.id, @events) unless stream.received_end
      @server.dispatch_stream(stream, @socket.remote_address, @socket.local_address) { finish_handler }
    rescue ex
      # Dispatch failed before the application fiber could take ownership.
      finish_handler
      raise ex
    end

    private def finish_handler
      @handlers.sub(1)
      @server.release_handler
    end

    def data(id, bytes)
      check LibKemalH2.consume_connection(@native, bytes.size)
      @streams[id]?.try &.input.try &.push(bytes)
    end

    def sent(frame)
      if frame.kind == LibKemalH2::RST_STREAM
        @last_reset_id = Math.max(@last_reset_id, frame.id)
        return
      end
      return unless frame.kind.in?(LibKemalH2::HEADERS, LibKemalH2::DATA)
      return unless frame.flags.bits_set?(LibKemalH2::END_STREAM)
      # An early response can finish before its upload (RFC 9113 §8.1).
      if (stream = @streams[frame.id]?) && !stream.received_end
        reset(frame.id, LibKemalH2::NO_ERROR)
      end
    end

    def closed(id)
      @streams.delete(id).try &.done
      @activity = Kemal::HTTP2.now
    end
  end
end
