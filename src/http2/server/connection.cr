module Kemal::HTTP2
  class Server < HTTP::Server
    protected def dispatch(io)
      raw = Transport.underlying(io) if io.is_a?(OpenSSL::SSL::Socket::Server)
      key = client_key(raw || io)
      client = nil
      # Reserve a slot before spawning so queued handshakes count as well.
      accepted = @guard.synchronize do
        limit = @max_connections
        if !@stopping && (!limit || @connections < limit) && (!key || admit_client?(key))
          client = @clients[key] if key
          @connections += 1
          @handshakes[raw] = Kemal::HTTP2.now if raw
          watch_deadlines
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
      spawn serve(io, raw, client)
    end

    private def capped_timeout(current, limit)
      Math.min(current || limit, limit)
    end

    private def negotiate_http2?(io, raw) : Bool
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
      unless io.alpn_protocol == "h2"
        io.write_timeout = previous_write
        return false
      end
      raise IO::Error.new("HTTP/2 requires TLS 1.2+") if io.tls_version.in?("TLSv1", "TLSv1.1")
      io.write_timeout = capped_timeout(previous_write, @stream_timeout)
      true
    end

    private def serve(io, raw, client)
      io.sync = false if io.is_a?(IO::Buffered)
      if io.is_a?(OpenSSL::SSL::Socket::Server) && negotiate_http2?(io, raw)
        session = Session.new(self, io, client)
        @guard.synchronize do
          return if @stopping
          @handshakes.delete(raw) if raw
          @sessions.add(session)
        end
        session.run
      else
        serve_fallback(io, raw, client)
      end
    rescue ex : IO::Error | OpenSSL::SSL::Error | HTTP::Server::ClientError
      Kemal::Log.debug(exception: ex) { "Connection ended" }
    ensure
      close_connection(io, raw, session, client)
    end

    private def close_connection(io, raw, session, client)
      io.close
    rescue IO::Error | OpenSSL::SSL::Error
      # The peer may already have closed its side of the TLS connection.
    ensure
      @guard.synchronize do
        @handshakes.delete(raw) if raw
        @sessions.delete(session) if session
        if fallback = @fallback.delete(Fiber.current)
          finish_handler(client) if fallback.busy
        end
        if client
          client.connections -= 1
          forget_client(client)
        end
        @connections -= 1
      end
    end
  end
end
