module Kemal::HTTP2
  class Server < HTTP::Server
    getter max_connections : Int32?
    getter max_handlers : Int32?
    getter max_client_connections : Int32?
    getter max_client_handlers : Int32?
    getter max_streams : Int32
    getter idle_timeout : Time::Span
    getter stream_timeout : Time::Span
    getter handshake_timeout : Time::Span
    getter fallback_timeout : Time::Span?
    getter headers_timeout : Time::Span
    # :nodoc:
    getter upload_pool = Input::Pool.new
    @guard = Lock.new
    @connections = 0
    @handlers = 0
    @handshakes = {} of IO => Instant
    @sessions = Set(Session).new
    @fallback = {} of Fiber => Fallback
    @stopping = false

    @handler : HTTP::Handler

    def initialize(handler : HTTP::Handler, *args, **options)
      initialize(*args, **options) { handler }
    end

    # Build middleware only after all listener options have been validated.
    def initialize(@max_streams = 100,
                   @idle_timeout = 60.seconds, @stream_timeout = 120.seconds,
                   @handshake_timeout = 10.seconds, @max_connections = 256,
                   @max_handlers = 128, @fallback_timeout = 60.seconds,
                   @headers_timeout = 30.seconds,
                   @max_client_connections = Server.client_share(max_connections),
                   @max_client_handlers = Server.client_share(max_handlers, max_streams), &)
      {max_connections: @max_connections, max_handlers: @max_handlers,
       max_client_connections: @max_client_connections,
       max_client_handlers: @max_client_handlers}.each do |name, limit|
        raise ArgumentError.new("#{name} must be positive") if limit && limit <= 0
      end
      raise ArgumentError.new("max_streams must be positive") unless @max_streams > 0
      {@idle_timeout, @stream_timeout, @handshake_timeout, @fallback_timeout, @headers_timeout}.each do |duration|
        raise ArgumentError.new("timeouts must be positive") if duration && duration <= Time::Span.zero
      end
      @handler = yield
      super(->handle_fallback(HTTP::Server::Context))
    end

    def max_headers_size=(size : Int32) : Int32
      validate_byte_limit("max_headers_size", size)
      super
    end

    def max_request_line_size=(size : Int32) : Int32
      validate_byte_limit("max_request_line_size", size)
      super
    end

    # HTTP/2 advertises an unsigned header budget. The HTTP/1.1 parser
    # reads up to size + 1 bytes when a line spans multiple buffers.
    private def validate_byte_limit(name, size)
      unless 0 <= size < Int32::MAX
        raise ArgumentError.new("#{name} must be between 0 and #{Int32::MAX - 1}")
      end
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
    private def admit_handler?(client) : Bool
      limit = @max_handlers
      return false if @stopping || (limit && @handlers >= limit)
      if client
        share = @max_client_handlers
        return false if share && client.handlers >= share
        client.handlers += 1
      end
      @handlers += 1
      true
    end

    # :nodoc:
    def reserve_handler(client : Client? = nil) : Bool
      @guard.synchronize { admit_handler?(client) }
    end

    # :nodoc:
    def release_handler(client : Client? = nil, *, completed = true) : Nil
      @guard.synchronize { finish_handler(client, completed) }
    end

    # Caller holds @guard. A failed spawn only rolls back the reservation.
    private def finish_handler(client, completed = true)
      @handlers -= 1
      if client
        client.handlers -= 1
        forget_client(client)
      end
      @completed_requests += 1 if completed
    end

    def close : Nil
      sessions, pending = @guard.synchronize do
        @stopping = true
        {@sessions.to_a, @handshakes.keys}
      end
      @upload_pool.close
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
  end
end

require "./compat/request_processor"
require "./server/*"
