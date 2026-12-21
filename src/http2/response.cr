module Kemal::HTTP2
  # Send a 103 without committing the final response. A route shared with
  # HTTP/1.1 can continue normally when hints are unavailable.
  def self.early_hints(context : HTTP::Server::Context, headers : HTTP::Headers) : Bool
    response = context.response
    return false unless response.is_a?(Response)
    response.early_hints(headers)
  end

  class Response < HTTP::Server::Response
    private CONNECTION_FIELDS = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te"}

    def initialize(@stream : Stream, @head : Bool)
      super(IO::Memory.new(0), "HTTP/2.0")
      install_body
    end

    # An explicit flush can precede the first DATA. Keep internal IO
    # buffer flushes (e.g. changing sync mode) from committing headers.
    def flush : Nil
      super
      body_output.flush_headers unless @head || closed?
    end

    # Kemal replaces buffered output when rendering an error page. Its
    # length must come from the replacement, including for HEAD requests.
    def discard_unsent_body : Bool
      return false unless super
      {% unless flag?(:without_zlib) %}
        if (wrapper = output).is_a?(CompressHandler::EncodedOutput)
          return false unless wrapper.discard
          headers.delete("Content-Encoding")
        end
      {% end %}
      headers.delete("ETag")
      headers.delete("Last-Modified")
      headers.delete("Content-Length")
      # A failed download must not turn the error page into an attachment.
      headers.delete("Content-Disposition")
      headers.delete("Content-Range") unless status_code == 416
      # Drop the old coding unless an installed output wrapper can still
      # encode the replacement as it is written.
      if output.is_a?(Body) || output.is_a?(Kemal::HeadRequestHandler::NullIO)
        headers.delete("Content-Encoding")
      end
      true
    end

    def upgrade(&block : IO ->) : Nil
      raise IO::Error.new("HTTP/2 does not support HTTP/1 upgrades")
    end

    # :nodoc:
    def early_hints(headers : HTTP::Headers) : Bool
      return false if wrote_headers? || closed?
      @stream.submit(fields_for("103", headers, interim: true), final: false, interim: true)
      true
    end

    # :nodoc:
    def write_headers
      # RFC 9110 §15. Only 200 through 599 can be final responses,
      # including when a handler bypasses the output buffer.
      unless (200..599).includes?(status_code)
        Kemal::Log.warn { "Invalid final HTTP/2 status #{status_code}" }
        body_output.discard_body
        headers.clear
        self.status_code = 500
        self.content_length = 0
      end
      # The stdlib infers a length from the output buffer on close. A 205
      # discards that buffer. HEAD and 304 may describe a representation.
      headers.delete("Content-Length") if status.no_content? || status.reset_content?
      # Kemal 1.15 can discard a 416 body before setting the replacement
      # status. Check the final status even when the handler flushes early.
      headers.delete("Content-Range") unless status_code.in?(206, 416)
      fields = fields_for(status_code.to_s, headers)
      # Middleware can still edit the header map after a flush. Validate
      # writes against the length sent in the final HEADERS block.
      body = body_output
      body.declared_length = fields.find { |name, _| name == "content-length" }.try { |field| field[1].to_i64? }
      mark_headers_written
      @stream.submit(fields, body.bodyless? || body.declared_length == 0, keep_input: !body.ending?)
    end

    private def fields_for(code, headers, *, interim = false)
      fields = [{":status", code}]
      nominated = headers["Connection"]?.try &.downcase.split(',').map(&.strip)
      headers.each do |name, values|
        name = name.downcase
        next if name.starts_with?(':') || CONNECTION_FIELDS.includes?(name)
        next if nominated.try &.includes?(name)
        next if interim && name == "content-length"
        values.each { |value| fields << {name, value.strip(" \t")} }
      end
      fields
    end

    # Retain stdlib buffering, cookie handling and reset. Only a single
    # response block per stream may be outstanding, even for a large file.
    private class Body < HTTP::Server::Response::Output
      property declared_length : Int64?
      getter? ending = false
      @finished = false
      @written = 0_i64

      def initialize(io, @stream : Stream, @discard_body : Bool)
        super(io)
      end

      def flush_headers
        ensure_headers_written
      end

      def discard_body
        @discard_body = true
      end

      def bodyless? : Bool
        status = response.status
        @discard_body || status.no_content? || status.reset_content? || status.not_modified?
      end

      private def unbuffered_write(slice : Bytes) : Nil
        ensure_headers_written
        return if bodyless?
        @written += slice.size
        if length = @declared_length
          raise IO::Error.new("Body exceeds Content-Length") if @written > length
          raise IO::Error.new("Incomplete response") if @ending && @written != length
        end
        @stream.write(slice, @ending)
        @finished = @ending
      end

      def close : Nil
        return if closed?
        @ending = true
        super
        # A header-only flush closed the response side while the handler
        # still owned the upload. It can now release any unread input.
        @stream.reset(LibKemalH2::NO_ERROR) if @stream.keep_input?
        return if bodyless?
        if length = @declared_length
          raise IO::Error.new("Incomplete response") unless @written == length
          return if length.zero?
        end
        @stream.write(Bytes.empty, true) unless @finished
      end
    end
  end
end

require "./compat/response"
