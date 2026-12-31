module Kemal::HTTP2
  class Server < HTTP::Server
    # :nodoc:
    def dispatch_stream(stream, remote, local, *, expects_continue = false, &finished : ->)
      spawn do
        begin
          handle_stream(stream, remote, local, expects_continue)
        ensure
          finished.call
        end
      end
    end

    private def handle_stream(stream, remote, local, expects_continue)
      response = Kemal::HTTP2::Response.new(stream, stream.method == "HEAD", @upload_pool)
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

      # Invite the upload only after the header-only checks have passed.
      # The session sends this event before any output from the handler.
      if expects_continue && stream.input
        stream.submit([{":status", "100"}], final: false, interim: true)
      end
      @handler.call(context_for(request, response, remote, local))
      response.close
    rescue ex
      # Application I/O can fail before any response reaches the client.
      # Only retry with a status while this stream can still send one.
      can_respond = !stream.closed? && !response.try(&.headers_sent?)
      if ex.is_a?(HTTP::Server::ClientError) || (ex.is_a?(IO::Error) && !can_respond)
        Kemal::Log.debug(exception: ex) { "HTTP/2 stream ended" }
        stream.reset
        return
      end
      Kemal::Log.error(exception: ex) { "Unhandled HTTP/2 stream exception" }
      if response && can_respond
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
