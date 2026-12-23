module Kemal::HTTP2
  class Server < HTTP::Server
    # The stdlib processes a keep-alive connection on its serving fiber.
    # Interrupt reads through the raw socket, never through a TLS object
    # owned by another fiber.
    private class Fallback
      getter io : IO
      getter raw : IO
      getter client : Client?
      property busy = false
      property expired = false
      # When the connection last started waiting for a complete request head.
      property waiting_since : Instant = Kemal::HTTP2.now

      def initialize(@io, @raw, @client)
      end
    end

    private def serve_fallback(io, raw, client)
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
        @fallback[Fiber.current] = Fallback.new(io, raw || io, client)
      end
      begin
        process_fallback(io)
      rescue ex : ArgumentError
        # The stdlib parser raises on an invalid method or Content-Length.
        # An error after an upgrade belongs to the application instead.
        raise ex if @guard.synchronize { @fallback[Fiber.current].busy }
        Kemal::Log.debug(exception: ex) { "Invalid HTTP/1.1 request" }
        HTTP::Server::Response.new(io).respond_with_status(400)
        io.flush
      end
    end

    private def handle_fallback(context : HTTP::Server::Context) : Nil
      client = @guard.synchronize do
        current = @fallback[Fiber.current]
        unless admit_handler?(current.client)
          @rejected_http1_requests += 1
          context.response.status_code = 503
          context.response.headers["Connection"] = "close"
          context.response.content_length = 0
          return
        end
        current.busy = true
        current
      end
      begin
        original_body = context.request.body
        @handler.call(context)
        return if context.response.upgrade_handler
        # RequestProcessor closes the connection if the original body still
        # has bytes to read. Keep clients from pooling it after an early reply.
        if !context.response.headers_sent? && unread_body?(original_body)
          context.response.headers["Connection"] = "close"
        end
        # Keep the socket busy through the final buffered write.
        context.response.close
        client.io.flush
      ensure
        # RequestProcessor may reuse the connection after ClientError.
        # Only an upgrade keeps its slot until connection teardown.
        unless context.response.upgrade_handler
          @guard.synchronize do
            client.busy = false
            client.waiting_since = Kemal::HTTP2.now
            finish_handler(client.client)
          end
        end
      end
    end

    private def unread_body?(body) : Bool
      case body
      when HTTP::FixedLengthContent then body.read_remaining > 0
      when HTTP::ChunkedContent     then !body.closed?
      else                               false
      end
    end
  end
end
