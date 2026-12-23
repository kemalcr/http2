module Kemal::HTTP2
  # The stdlib restores @original_output on reset. Install our body in both
  # slots so that middleware wrapping the output can still be reset.
  class Response < HTTP::Server::Response
    # Middleware can insert a non-closing IO between any two of these
    # layers. Keep each built-in output until it is unwrapped or reset.
    @head_output : Kemal::HeadRequestHandler::NullIO?
    {% unless flag?(:without_zlib) %}
      @encoded_output : CompressHandler::EncodedOutput?
    {% end %}

    def output=(output : IO) : IO
      case output
      when Body
        @head_output = nil
      when Kemal::HeadRequestHandler::NullIO
        @head_output = output
      end
      {% unless flag?(:without_zlib) %}
        if output.is_a?(CompressHandler::EncodedOutput)
          @encoded_output = output
        elsif output.is_a?(Body) || output.is_a?(Kemal::HeadRequestHandler::NullIO) ||
              @encoded_output.try(&.wraps?(output))
          @encoded_output = nil
        end
      {% end %}
      super
    end

    private def install_body
      body = Body.new(@io, @stream, @head)
      body.response = self
      @output = @original_output = body
    end

    private def body_output : Body
      @original_output.as(Body)
    end

    # MultiWriter forwards the same bytes to every destination. A copy
    # through an application encoder can still require its own coding.
    private def forwards_to_adapter?(io : IO) : Bool
      return true if io.same?(body_output) || io.same?(@head_output)
      {% unless flag?(:without_zlib) %}
        return true if io.same?(@encoded_output)
      {% end %}
      io.is_a?(IO::MultiWriter) && io.@writers.any? { |writer| forwards_to_adapter?(writer) }
    end

    private def mark_headers_written
      @wrote_headers = true
    end
  end
end
