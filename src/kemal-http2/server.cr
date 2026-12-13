module Kemal::HTTP2
  class Server < HTTP::Server
    getter max_connections : Int32?
    getter max_handlers : Int32?
    getter max_streams : Int32
    getter idle_timeout : Time::Span
    getter stream_timeout : Time::Span
    getter handshake_timeout : Time::Span
    getter fallback_timeout : Time::Span?
    @guard = Lock.new
    @connections = 0
    @handlers = 0
    @handshakes = Set(IO).new
    @sessions = Set(Session).new
    @fallback = {} of Fiber => Fallback
    @stopping = false

    # The stdlib processes a keep-alive connection on its serving fiber.
    # Interrupt reads through the raw socket, never through a TLS object
    # owned by another fiber.
    private class Fallback
      getter io : IO
      getter raw : IO
      property busy = false

      def initialize(@io, @raw)
      end
    end

    @handler : HTTP::Handler

    def initialize(handler : HTTP::Handler, *args, **options)
      initialize(*args, **options) { handler }
    end

    # Build middleware only after all listener options have been validated.
    def initialize(@max_streams = 100,
                   @idle_timeout = 60.seconds, @stream_timeout = 120.seconds,
                   @handshake_timeout = 10.seconds, @max_connections = 256,
                   @max_handlers = 128, @fallback_timeout = 60.seconds, &)
      if (limit = @max_connections) && limit <= 0
        raise ArgumentError.new("max_connections must be positive")
      end
      if (limit = @max_handlers) && limit <= 0
        raise ArgumentError.new("max_handlers must be positive")
      end
      raise ArgumentError.new("max_streams must be positive") unless @max_streams > 0
      {@idle_timeout, @stream_timeout, @handshake_timeout, @fallback_timeout}.each do |duration|
        raise ArgumentError.new("timeouts must be positive") if duration && duration <= Time::Span.zero
      end
      @handler = yield
      super(->handle_fallback(HTTP::Server::Context))
    end

    # All accepted sockets, including TLS negotiation and HTTP/1.1 fallback.
    def active_connections : Int32
      @guard.synchronize { @connections }
    end

    def pending_handshakes : Int32
      @guard.synchronize { @handshakes.size }
    end

    def active_sessions : Int32
      @guard.synchronize { @sessions.size }
    end

    # Includes application work still running after an HTTP/2 disconnect.
    def active_handlers : Int32
      @guard.synchronize { @handlers }
    end

    # Caller holds @guard. HTTP/1.1 upgrades keep the slot until teardown.
    private def admit_handler? : Bool
      limit = @max_handlers
      return false if @stopping || (limit && @handlers >= limit)
      @handlers += 1
      true
    end

    # :nodoc:
    def reserve_handler : Bool
      @guard.synchronize { admit_handler? }
    end

    # :nodoc:
    def release_handler(*, completed = true) : Nil
      @guard.synchronize { finish_handler(completed) }
    end

    # Caller holds @guard. A failed spawn only rolls back the reservation.
    private def finish_handler(completed = true)
      @handlers -= 1
      @completed_requests += 1 if completed
    end

    def close : Nil
      sessions, pending = @guard.synchronize do
        @stopping = true
        {@sessions.to_a, @handshakes.to_a}
      end
      sessions.each(&.stop)
      pending.each { |raw| disconnect(raw) }
      super
      # RequestProcessor#close prevents another iteration, but doesn't
      # interrupt an idle keep-alive reader already waiting for a request.
      idle = @guard.synchronize { @fallback.values.reject(&.busy) }
      idle.each { |client| disconnect(client.raw) }
    end

    # Close may run inside a route. Only the listener waits for the response
    # frames, including those queued after Kemal's handler chain has returned.
    def listen : Nil
      super
      deadline = Kemal::HTTP2.now + Kemal.config.shutdown_timeout
      until drained?
        if Kemal::HTTP2.now >= deadline
          @guard.synchronize { @sessions.to_a }.each(&.force_close)
          @guard.synchronize { @fallback.values }.each { |client| disconnect(client.raw) }
          # Give the connection fibers a bounded opportunity to release
          # readers and writers after interrupting blocked network I/O.
          cleanup = Kemal::HTTP2.now + 1.second
          until drained? || Kemal::HTTP2.now >= cleanup
            sleep 5.milliseconds
          end
          break
        end
        sleep 5.milliseconds
      end
    end

    private def drained?
      @guard.synchronize { @connections.zero? }
    end

    private def disconnect(io)
      io.close
    rescue IO::Error
    end

    protected def dispatch(io)
      raw = Transport.underlying(io) if io.is_a?(OpenSSL::SSL::Socket::Server)
      # Reserve a slot before spawning so queued handshakes count as well.
      accepted = @guard.synchronize do
        limit = @max_connections
        if !@stopping && (!limit || @connections < limit)
          @connections += 1
          @handshakes.add(raw) if raw
          true
        else
          @rejected_connections += 1
          false
        end
      end
      unless accepted
        disconnect(raw || io)
        return
      end
      spawn serve(io, raw)
    end

    private def capped_timeout(current, limit)
      Math.min(current || limit, limit)
    end

    private def serve(io, raw)
      io.sync = false if io.is_a?(IO::Buffered)
      if io.is_a?(OpenSSL::SSL::Socket::Server)
        previous = io.read_timeout
        previous_write = io.write_timeout
        io.read_timeout = capped_timeout(previous, @handshake_timeout)
        io.write_timeout = capped_timeout(previous_write, @handshake_timeout)
        begin
          Transport.accept(io, raw)
        rescue ex : IO::Error | OpenSSL::SSL::Error
          @guard.synchronize { @handshake_failures += 1 unless @stopping }
          raise ex
        end
        io.read_timeout = previous
        if io.alpn_protocol == "h2"
          raise IO::Error.new("HTTP/2 requires TLS 1.2+") if io.tls_version.in?("TLSv1", "TLSv1.1")
          io.write_timeout = capped_timeout(previous_write, @stream_timeout)
          session = Session.new(self, io)
          @guard.synchronize do
            return if @stopping
            @handshakes.delete(raw) if raw
            @sessions.add(session)
          end
          session.run
          return
        end
        io.write_timeout = previous_write
      end

      # Keep stricter listener timeouts. These apply to blocking socket I/O
      # between requests, during processing and after HTTP/1.1 upgrades.
      if duration = @fallback_timeout
        if io.is_a?(Socket) || io.is_a?(OpenSSL::SSL::Socket::Server)
          io.read_timeout = capped_timeout(io.read_timeout, duration)
          io.write_timeout = capped_timeout(io.write_timeout, duration)
        end
      end
      @guard.synchronize do
        return if @stopping
        @handshakes.delete(raw) if raw
        @fallback[Fiber.current] = Fallback.new(io, raw || io)
      end
      process_fallback(io)
    rescue ex : IO::Error | OpenSSL::SSL::Error
      Kemal::Log.debug(exception: ex) { "Connection ended" }
    ensure
      begin
        io.close
      rescue IO::Error | OpenSSL::SSL::Error
        # The peer may already have closed its side of the TLS connection.
      ensure
        @guard.synchronize do
          @handshakes.delete(raw) if raw
          @sessions.delete(session) if session
          if client = @fallback.delete(Fiber.current)
            finish_handler if client.busy
          end
          @connections -= 1
        end
      end
    end

    private def handle_fallback(context : HTTP::Server::Context) : Nil
      client = @guard.synchronize do
        unless admit_handler?
          @rejected_http1_requests += 1
          context.response.status_code = 503
          context.response.headers["Connection"] = "close"
          context.response.content_length = 0
          return
        end
        current = @fallback[Fiber.current]
        current.busy = true
        current
      end
      begin
        @handler.call(context)
        return if context.response.upgrade_handler
        # Keep the socket busy through the final buffered write.
        context.response.close
        client.io.flush
      ensure
        # RequestProcessor may reuse the connection after ClientError.
        # Only an upgrade keeps its slot until connection teardown.
        unless context.response.upgrade_handler
          @guard.synchronize do
            client.busy = false
            finish_handler
          end
        end
      end
    end

    # :nodoc:
    def dispatch_stream(stream, remote, local, &finished : ->)
      spawn do
        begin
          handle_stream(stream, remote, local)
        ensure
          finished.call
        end
      end
    end

    private def handle_stream(stream, remote, local)
      response = Kemal::HTTP2::Response.new(stream, stream.method == "HEAD")
      if stream.method == "CONNECT"
        response.respond_with_status(501)
        return
      end
      if stream.path.bytesize > max_request_line_size
        response.respond_with_status(414)
        return
      end
      begin
        request = Kemal::HTTP2::Request.from_stream(stream)
      rescue ArgumentError
        response.respond_with_status(400)
        return
      end

      @handler.call(context_for(request, response, remote, local))
      response.close
    rescue ex : IO::Error | HTTP::Server::ClientError
      Kemal::Log.debug(exception: ex) { "HTTP/2 stream ended" }
      stream.reset
    rescue ex
      Kemal::Log.error(exception: ex) { "Unhandled HTTP/2 stream exception" }
      if response && !response.headers_sent?
        begin
          response.respond_with_status(500)
        rescue IO::Error | HTTP::Server::ClientError
          stream.reset
        end
      else
        stream.reset
      end
    end
  end
end

require "./compat/request_processor"
require "./server/stats"
