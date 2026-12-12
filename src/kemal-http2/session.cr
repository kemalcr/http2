module Kemal::HTTP2
  # The session and its stream map are confined to run's fiber. All native
  # callbacks finish synchronously. Only events cross the application boundary.
  class Session
    @native = Pointer(Void).null
    @streams = {} of Int32 => Stream
    @events = Channel(Event).new(16)
    @stop = Channel(Nil).new
    @abort = Channel(Nil).new
    @draining = false
    @last_id = 0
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
        break if @draining && @streams.empty?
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
          n = LibKemalH2.receive(@native, bytes, bytes.size)
          check(n)
          raise IO::Error.new("Incomplete input processing") if n != bytes.size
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

    # A client can wait for this interim response before sending any DATA.
    # Keep the stream open for the handler's eventual final response.
    private def send_continue(id)
      status = LibKemalH2::Field.new(name: ":status".to_unsafe, namelen: 7,
        value: "100".to_unsafe, valuelen: 3, flags: 0_u8)
      check LibKemalH2.submit_headers(@native, 0, id, nil, pointerof(status), 1, nil)
    end

    private def respond(event : Headers)
      # submit_response copies both the field bytes and the provider.
      fields = event.fields.map do |name, value|
        LibKemalH2::Field.new(name: name.to_unsafe, namelen: name.bytesize,
          value: value.to_unsafe, valuelen: value.bytesize,
          flags: (name == "set-cookie" ? 1_u8 : 0_u8))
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
          owner.callback { owner.header(frame.value.id, name, n, value, v) }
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

    def header(id, name, n, value, v)
      stream = @streams[id] ||= Stream.new(id, @events)
      return if stream.rejected
      stream.field_bytes += n.to_i + v.to_i + 32
      if stream.field_bytes > @server.max_headers_size
        stream.rejected = true
        reset(id, LibKemalH2::CANCEL)
        return
      end
      return if stream.started # Trailers never overwrite request metadata.
      key = String.new(name, n.to_i)
      text = String.new(value, v.to_i)
      case key
      when ":method"    then stream.method = text
      when ":path"      then stream.path = text
      when ":authority" then stream.authority = text
      else
        stream.headers.add(key, text) unless key.starts_with?(':')
      end
    end

    def frame(frame)
      if frame.kind == LibKemalH2::GOAWAY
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
      if @draining || @stop.closed? || @streams.size > @server.max_streams
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      @last_id = stream.id
      stream.started = true
      if expectation = stream.headers["expect"]?
        unless expectation.downcase == "100-continue"
          respond(Headers.new(stream.id, [{":status", "417"}], true))
          return
        end
        send_continue(stream.id) unless stream.received_end
      end
      stream.input = Input.new(stream.id, @events) unless stream.received_end
      @server.dispatch_stream(stream, @socket.remote_address, @socket.local_address)
    end

    def data(id, bytes)
      check LibKemalH2.consume_connection(@native, bytes.size)
      @streams[id]?.try &.input.try &.push(bytes)
    end

    def sent(frame)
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
