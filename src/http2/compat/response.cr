module Kemal::HTTP2
  # The stdlib restores @original_output on reset. Install our body in both
  # slots so that middleware wrapping the output can still be reset.
  class Response < HTTP::Server::Response
    # An application may wrap the response in an IO that forwards writes
    # but leaves its destination open. Keep access to the last built-in
    # layer so its buffer, HEAD count or compressor can still be finalized.
    @managed_output : IO?

    def output=(output : IO) : IO
      if output.is_a?(Body) || output.is_a?(Kemal::HeadRequestHandler::NullIO)
        @managed_output = output
      end
      {% unless flag?(:without_zlib) %}
        @managed_output = output if output.is_a?(CompressHandler::EncodedOutput)
      {% end %}
      super
    end

    private def managed_output : IO
      @managed_output || body_output
    end

    private def install_body
      body = Body.new(@io, @stream, @head)
      body.response = self
      @output = @original_output = body
    end

    private def body_output : Body
      @original_output.as(Body)
    end

    private def mark_headers_written
      @wrote_headers = true
    end
  end
end
