module Kemal::HTTP2
  private DIGEST_FIELDS = {"Content-Digest", "Repr-Digest", "Digest", "Content-MD5"}

  # Send a 103 without committing the final response. A route shared with
  # HTTP/1.1 can continue normally when hints are unavailable.
  def self.early_hints(context : HTTP::Server::Context, headers : HTTP::Headers) : Bool
    response = context.response
    return false unless response.is_a?(Response)
    response.early_hints(headers)
  end

  class Response < HTTP::Server::Response
    # libnghttp2 drops a header block over 64 KiB and leaves the stream open.
    # Its estimate adds 12 bytes per field. Leave room for a Date field.
    private MAX_HEADER_BLOCK = 65_536 - 128

    private CONNECTION_FIELDS = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te"}

    # HTTP/1.1 reuses a response for the next request. This response
    # stays bound to one stream, which can have only one final status.
    def reset : Nil
      raise IO::Error.new("Headers already sent") if headers_sent?
      super
      # Reset detaches middleware. HEAD still needs a fresh byte counter
      # so a flush or a large write cannot commit the replacement early.
      self.output = @head ? Kemal::HeadRequestHandler::NullIO.new(self) : body_output
    end

    def close : Nil
      super
      # Finish compression before publishing the HEAD count or final DATA.
      {% unless flag?(:without_zlib) %}
        if encoder = @encoded_output
          encoder.close unless encoder.same?(output) || encoder.closed?
        end
      {% end %}
      @head_output.try &.close
      body_output.close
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
      remove_coding = false
      {% unless flag?(:without_zlib) %}
        if encoder = @encoded_output
          remove_coding = encoder.encoded?
          return false unless encoder.discard
        end
      {% end %}
      @head_output.try &.reset unless output.is_a?(Kemal::HeadRequestHandler::NullIO)
      body_output.reset unless output.is_a?(Body)
      headers.delete("ETag")
      headers.delete("Last-Modified")
      DIGEST_FIELDS.each { |name| headers.delete(name) }
      headers.delete("Content-Length")
      # A replacement page has its own location and range policy.
      headers.delete("Content-Location")
      headers.delete("Accept-Ranges")
      headers.delete("Content-Disposition")
      headers.delete("Content-Range") unless status_code == 416
      # Drop the old coding unless an installed output wrapper can still
      # encode the replacement as it is written.
      if remove_coding || forwards_to_adapter?(output)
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
      fields = fields_for("103", headers, interim: true)
      return false unless fits_header_block?(fields)
      @stream.submit(fields, final: false, interim: true)
      true
    end

    # :nodoc:
    def write_headers
      {% unless flag?(:without_zlib) %}
        @encoded_output.try &.prepare_headers
      {% end %}
      # The stdlib infers a length from the output buffer on close. A 205
      # discards that buffer. HEAD and 304 may describe a representation.
      headers.delete("Content-Length") if status.no_content? || status.reset_content?
      # Kemal 1.15 can discard a 416 body before setting the replacement
      # status. Check the final status even when the handler flushes early.
      headers.delete("Content-Range") unless status_code.in?(206, 416)
      # Only 200 through 599 can be final responses.
      fields = if (200..599).includes?(status_code)
                 fields_for(status_code == 200 ? "200" : status_code.to_s, headers)
               else
                 invalid_response("status #{status_code}")
               end
      fields = invalid_response("header size") unless fits_header_block?(fields)
      mark_headers_written
      body_output.submit_headers(fields)
    end

    private def fits_header_block?(fields) : Bool
      fields.sum(0_i64) { |name, value| name.bytesize.to_i64 + value.bytesize + 12 } <= MAX_HEADER_BLOCK
    end

    private def invalid_response(reason)
      Kemal::Log.warn { "Invalid final HTTP/2 #{reason}" }
      body_output.discard_body
      headers.clear
      self.status_code = 500
      self.content_length = 0
      [{":status", "500"}, {"content-length", "0"}]
    end

    private def fields_for(code, headers, *, interim = false)
      fields = Array(Tuple(String, String)).new(6)
      fields << {":status", code}
      nominated = headers["Connection"]?.try &.downcase.split(',').map(&.strip)
      each_response_field(headers) do |name, values|
        # Reuse the lowercase spellings of Kemal's default response fields.
        name = case name
               when "Content-Type"   then "content-type"
               when "Content-Length" then "content-length"
               when "Date"           then "date"
               when "X-Powered-By"   then "x-powered-by"
               else                       name.downcase
               end
        next if name.starts_with?(':') || CONNECTION_FIELDS.includes?(name)
        next if nominated.try &.includes?(name)
        if name == "content-length"
          next if interim
          return invalid_response("Content-Length") unless length = parse_length(values)
          # Middleware can edit the header map after a flush. Check writes
          # against the single length actually sent in the final HEADERS.
          return invalid_response("Content-Length") unless body_output.declare_length(length)
          fields << {name, length.to_s}
        else
          values.each { |value| fields << {name, value.strip(" \t")} }
        end
      end
      fields
    end

    # A repeated length may also have been folded into a comma list.
    # Every member must contain the same nonnegative decimal length.
    private def parse_length(values) : Int64?
      length = nil
      values.each do |line|
        line.split(',') do |member|
          value = member.strip(" \t")
          return if value.starts_with?('+') || value.starts_with?('-')
          return unless n = value.to_i64?(whitespace: false)
          return if length && length != n
          length = n
        end
      end
      length
    end

    # Retain stdlib buffering, cookie handling and reset. Only a single
    # response block per stream may be outstanding, even for a large file.
    private class Body < HTTP::Server::Response::Output
      @declared_length : Int64?
      @ending = false
      @finished = false
      @pooled = false
      @released = false
      @pending_headers : Array(Tuple(String, String))?
      @written = 0_i64

      def initialize(io, @stream : Stream, @discard_body : Bool, @pool : BufferPool?)
        super(io)
      end

      # When close is about to flush the entire buffered response, send
      # its headers with the last write. Explicit flushes still publish
      # headers immediately, even if DATA is blocked by flow control.
      def submit_headers(fields)
        final = bodyless? || @declared_length == 0
        if @ending && !final && @out_count > 0
          @pending_headers = fields
        else
          @stream.submit(fields, final, keep_input: !@ending)
        end
      end

      def flush_headers
        ensure_headers_written
      end

      def discard_body
        @discard_body = true
      end

      # On a buffered close the entire body is known before HEADERS.
      # A direct write only sets a lower bound. HEAD and 304 can
      # describe a representation without sending it.
      def declare_length(length : Int64) : Bool
        unless bodyless?
          return false if @written > length
          return false if @ending && @out_count != length
        end
        @declared_length = length
        true
      end

      private def bodyless? : Bool
        status = response.status
        @discard_body || status.no_content? || status.reset_content? || status.not_modified?
      end

      private def unbuffered_write(slice : Bytes) : Nil
        @written += slice.size
        ensure_headers_written
        return if bodyless?
        if length = @declared_length
          raise IO::Error.new("Body exceeds Content-Length") if @written > length
          raise IO::Error.new("Incomplete response") if @ending && @written != length
        end
        fields = @pending_headers
        @pending_headers = nil
        @stream.write(slice, @ending, fields)
        @finished = @ending
      end

      def close : Nil
        return if closed?
        @ending = true
        super
        # The final flush has returned. No borrowed bytes are outstanding.
        release_buffer
        # A header-only flush closed the response side while the handler
        # still owned the upload. It can now release any unread input.
        @stream.reset(LibKemalH2::NO_ERROR) if @stream.keep_input?
        return if bodyless?
        if length = @declared_length
          raise IO::Error.new("Incomplete response") unless @written == length
          return if length.zero?
        end
        @stream.write(Bytes.empty, true) unless @finished
      rescue ex : IO::Error
        # The stdlib closes the buffer even if its last flush failed.
        # Kemal can then catch the exception and skip the closed response.
        @stream.reset if response.headers_sent?
        raise ex
      end
    end
  end
end

require "./compat/response"
