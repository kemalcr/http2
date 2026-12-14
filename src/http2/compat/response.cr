module Kemal::HTTP2
  # The stdlib restores @original_output on reset. Install our body in both
  # slots so that middleware wrapping the output can still be reset.
  class Response < HTTP::Server::Response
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
