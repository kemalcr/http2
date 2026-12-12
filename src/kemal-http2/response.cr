module Kemal::HTTP2
  class Response < HTTP::Server::Response
    private CONNECTION_FIELDS = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te"}

    def initialize(@stream : Stream, @head : Bool)
      super(IO::Memory.new(0), "HTTP/2.0")
      body = Body.new(@io, @stream, @head)
      body.response = self
      @output = @original_output = body
    end

    def upgrade(&block : IO ->) : Nil
      raise IO::Error.new("HTTP/2 does not support HTTP/1 upgrades")
    end

    # :nodoc:
    def write_headers
      fields = [{":status", status_code.to_s}]
      nominated = headers["Connection"]?.try &.downcase.split(',').map(&.strip)
      headers.each do |name, values|
        name = name.downcase
        next if name.starts_with?(':') || CONNECTION_FIELDS.includes?(name)
        next if nominated.try &.includes?(name)
        values.each { |value| fields << {name, value} }
      end

      @wrote_headers = true
      @stream.submit(fields, @head || status.no_content? || status.not_modified? || headers["Content-Length"]?.try(&.to_i64?) == 0)
    end

    # Retain stdlib buffering, cookie handling and reset. Only a single
    # response block per stream may be outstanding, even for a large file.
    private class Body < HTTP::Server::Response::Output
      @ending = false
      @finished = false
      @written = 0_i64

      def initialize(io, @stream : Stream, @head : Bool)
        super(io)
      end

      private def unbuffered_write(slice : Bytes) : Nil
        ensure_headers_written
        return if @head || response.status.no_content? || response.status.not_modified?
        @written += slice.size
        if length = response.headers["Content-Length"]?.try(&.to_i64?)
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
        return if @head || response.status.no_content? || response.status.not_modified?
        if length = response.headers["Content-Length"]?.try(&.to_i64?)
          raise IO::Error.new("Incomplete response") unless @written == length
          return if length.zero?
        end
        @stream.write(Bytes.empty, true) unless @finished
      end
    end
  end
end
