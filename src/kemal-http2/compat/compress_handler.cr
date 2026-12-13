module Kemal::HTTP2
  # The stdlib wraps even identity responses. Restore the original buffer
  # or HEAD counter so Kemal can discard pending bytes on an exception.
  private class CompressHandler < HTTP::CompressHandler
    def call(context : HTTP::Server::Context) : Nil
      response = context.response
      original = response.output
      begin
        super
      rescue ex
        unless response.headers_sent? || response.closed?
          response.output = original
          # The HTTP/1.1 fallback in Kemal 1.15.0 only resets the buffer.
          response.headers.delete("Content-Encoding")
          response.headers.delete("Content-Length")
        end
        raise ex
      end
    end
  end
end
