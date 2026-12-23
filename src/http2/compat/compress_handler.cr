module Kemal::HTTP2
  # The stdlib wraps even identity responses. Restore the original buffer
  # or HEAD counter so Kemal can discard pending bytes on an exception.
  private class CompressHandler < HTTP::CompressHandler
    def call(context : HTTP::Server::Context) : Nil
      response = context.response
      original = response.output
      begin
        {% unless flag?(:without_zlib) %}
          if response.is_a?(Kemal::HTTP2::Response)
            response.output = EncodedOutput.new(original, context)
            call_next(context)
            return
          end
        {% end %}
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

    {% unless flag?(:without_zlib) %}
      # Decide at the first write, after the route selects a status and
      # representation. HEAD uses the same writer over Kemal's byte counter.
      class EncodedOutput < IO
        @decided = false
        @vary : String?
        @coding : String?
        @encoded_etag : String?
        @io : IO

        def initialize(@original : IO, @context : HTTP::Server::Context)
          @io = @original
        end

        def encoded? : Bool
          !@coding.nil?
        end

        def wraps?(output : IO) : Bool
          @original.same?(output)
        end

        # Closing the old writer would publish the discarded bytes. The
        # response resets its own buffer and HEAD count, even behind a tee.
        def discard : Bool
          unless @original.is_a?(HTTP::Server::Response::Output) ||
                 @original.is_a?(Kemal::HeadRequestHandler::NullIO) ||
                 @original.is_a?(IO::MultiWriter)
            return false
          end
          @io = @original
          @decided = false
          @vary = @coding = @encoded_etag = nil
          true
        end

        # A middleware can replace headers after the first write. Once
        # encoded, the buffered bytes still require the selected coding.
        def prepare_headers
          headers = @context.response.headers
          if @vary && headers["Vary"]? != @vary
            Kemal::Utils.append_vary(headers, "Accept-Encoding")
          end
          return unless coding = @coding
          headers["Content-Encoding"] = coding unless headers["Content-Encoding"]? == coding
          return unless tag = headers["ETag"]?
          return if tag == @encoded_etag
          headers["ETag"] = @encoded_etag = Kemal::Utils.etag_with_coding(tag.strip(" \t"), coding)
        end

        def read(slice : Bytes) : NoReturn
          raise IO::Error.new("Response bodies are write only")
        end

        def write(slice : Bytes) : Nil
          return if slice.empty?
          destination(writing: true).write(slice)
        end

        def flush : Nil
          # An early GET flush commits identity. Match that choice on HEAD
          # even though its headers wait for the final byte count.
          destination.flush
        end

        def close : Nil
          destination.close
        end

        def closed? : Bool
          @io.closed?
        end

        # Middleware may restore the source length after the first write.
        # Leave the wire length to the body buffer or HEAD counter on close.
        private def destination(*, writing = false) : IO
          select_coding(writing: writing) unless @decided
          if @coding && !@context.response.headers_sent?
            @context.response.headers.delete("Content-Length")
          end
          @io
        end

        private def select_coding(*, writing)
          @decided = true
          response = @context.response
          headers = response.headers
          return if response.headers_sent? || headers.has_key?("Content-Encoding")
          return if response.status_code.in?(204, 205)

          # Vary also applies to identity responses and cache validation.
          Kemal::Utils.append_vary(headers, "Accept-Encoding")
          @vary = headers["Vary"]
          # A 206 already describes byte offsets in the selected representation.
          return unless writing && !response.status_code.in?(206, 304)
          # send_file sets a range policy and known size for stored bytes.
          # Its HEAD fast path uses that size without writing to this IO.
          return if headers.has_key?("Accept-Ranges") && headers.has_key?("Content-Length")

          accept = @context.request.headers["Accept-Encoding"]?
          coding = Kemal::Utils.select_content_coding(accept, {"gzip", "deflate"})
          return unless coding && coding != "identity"
          # Re-encoding would invalidate an application-supplied digest.
          return if DIGEST_FIELDS.any? { |name| headers.has_key?(name) }

          @coding = coding
          prepare_headers
          @io = case coding
                when "gzip"
                  # A strong ETag must describe the same bytes across requests.
                  writer = Compress::Gzip::Writer.new(@io, sync_close: true)
                  writer.header.modification_time = Time.unix(0)
                  writer
                else
                  Compress::Zlib::Writer.new(@io, sync_close: true)
                end
        end
      end
    {% end %}
  end
end
