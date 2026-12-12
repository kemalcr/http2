module Kemal::HTTP2
  class Server < HTTP::Server
    def initialize(@handler : HTTP::Handler)
      super(@handler)
    end

    protected def dispatch(io)
      spawn serve(io)
    end

    private def serve(io)
      io.sync = false if io.is_a?(IO::Buffered)
      if io.is_a?(OpenSSL::SSL::Socket::Server)
        io.accept
        if io.alpn_protocol == "h2"
          serve_h2(io)
          return
        end
      end

      # The stdlib processor still owns HTTP/1.1, including WebSocket upgrades.
      {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
        @processor.process(io, io)
      {% else %}
        @processor.process(io)
      {% end %}
    rescue ex : IO::Error | OpenSSL::SSL::Error
      Kemal::Log.debug(exception: ex) { "Connection ended" }
    ensure
      begin
        io.close
      rescue IO::Error | OpenSSL::SSL::Error
        # The peer may already have closed its side of the TLS connection.
      end
    end

    private def serve_h2(io)
      # Readers waiting for request DATA need to wake up if their peer
      # disconnects before END_STREAM. Only the receive loop touches this map.
      readers = {} of Int32 => ::HTTP2::Data
      connection = ::HTTP2::Connection.new(io, ::HTTP2::Connection::Type::SERVER)
      # Stream#send_headers uses one mutable HPACK encoder per connection
      # before taking the connection's frame write lock.
      encoder_lock = Sync::Mutex.new
      connection.read_client_preface
      connection.write_settings
      first = connection.receive
      unless first && first.type.settings? && !first.flags.ack?
        raise ::HTTP2::Error.protocol_error("Expected initial SETTINGS")
      end

      loop do
        next unless frame = connection.receive
        case frame.type
        when .headers?
          if frame.stream.trailers?
            readers.delete(frame.stream.id)
            next
          end
          if closed?
            frame.stream.send_rst_stream(:refused_stream)
          else
            # Capture END_STREAM before another frame changes stream.state.
            readers[frame.stream.id] = frame.stream.data unless frame.flags.end_stream?
            spawn handle_stream(io, frame.stream, !frame.flags.end_stream?, encoder_lock)
          end
        when .data?
          readers.delete(frame.stream.id) if frame.flags.end_stream?
        when .rst_stream?
          readers.delete(frame.stream.id).try &.close
        when .goaway?
          break
        when .push_promise?
          raise ::HTTP2::Error.protocol_error("Unexpected PUSH_PROMISE")
        end
      end
    rescue ex : ::HTTP2::Error
      connection.try &.close(error: ex)
    ensure
      readers.try &.each_value(&.close)
      connection.try &.close
    end

    private def handle_stream(io, stream, has_body, encoder_lock)
      response = Kemal::HTTP2::Response.new(stream, stream.headers[":method"] == "HEAD", encoder_lock)
      if stream.headers[":method"] == "CONNECT"
        response.respond_with_status(501)
        return
      end

      begin
        request = Kemal::HTTP2::Request.from_stream(stream, has_body)
      rescue ArgumentError
        response.respond_with_status(400)
        return
      end

      @handler.call(context_for(io, request, response))
      response.close
    rescue ex : ::HTTP2::Error | IO::Error | HTTP::Server::ClientError
      Kemal::Log.debug(exception: ex) { "HTTP/2 stream ended" }
      abort_stream(stream)
    rescue ex
      Kemal::Log.error(exception: ex) { "Unhandled HTTP/2 stream exception" }
      abort_stream(stream)
    end

    private def abort_stream(stream)
      stream.send_rst_stream(:internal_error) if stream.active?
    rescue ::HTTP2::Error | IO::Error | OpenSSL::SSL::Error
      # The client disconnected during the reset.
    end

    private def context_for(io, request, response)
      {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
        request.remote_address = io.remote_address
        request.local_address = io.local_address
        HTTP::Server::Context.new(request, response)
      {% else %}
        HTTP::Server::Context.new(request, response, remote_address: io.remote_address, local_address: io.local_address)
      {% end %}
    end
  end
end
