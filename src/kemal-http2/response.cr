module Kemal::HTTP2
  class Response < HTTP::Server::Response
    private CONNECTION_FIELDS = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te"}

    def initialize(@stream : ::HTTP2::Stream, @head : Bool, @encoder_lock : Sync::Mutex)
      # No HTTP/1 status line or chunk framing may reach the TLS socket.
      super(IO::Memory.new(0), "HTTP/2.0")
      body = Body.new(@io, @stream)
      body.response = self
      @output = @original_output = body
    end

    def upgrade(&block : IO ->) : Nil
      raise IO::Error.new("HTTP/2 does not support HTTP/1 upgrades")
    end

    # :nodoc:
    def write_headers
      fields = HTTP::Headers{":status" => status_code.to_s}
      nominated = headers["Connection"]?.try &.downcase.split(',').map(&.strip)
      headers.each do |name, values|
        name = name.downcase
        next if name.starts_with?(':') || CONNECTION_FIELDS.includes?(name)
        next if nominated.try &.includes?(name)
        fields[name] = values
      end

      @wrote_headers = true
      @encoder_lock.synchronize do
        if @head || status.no_content? || status.not_modified?
          @stream.send_headers(fields, ::HTTP2::Frame::Flags::END_STREAM)
        else
          @stream.send_headers(fields)
        end
      end
    end

    # Keep stdlib buffering, cookie handling, automatic Content-Length and
    # Output#reset. Kemal relies on reset to discard an unsent error body.
    private class Body < HTTP::Server::Response::Output
      def initialize(io, @stream : ::HTTP2::Stream)
        super(io)
      end

      private def unbuffered_write(slice : Bytes) : Nil
        ensure_headers_written
        return if response.status.no_content? || response.status.not_modified?
        raise IO::Error.new("HTTP/2 stream closed") unless writable?
        @stream.send_data(slice)
      end

      private def writable?
        @stream.state.open? || @stream.state.half_closed_remote?
      end

      def close : Nil
        return if closed?
        super
        @stream.send_data("", ::HTTP2::Frame::Flags::END_STREAM) if writable?
      end
    end
  end
end
