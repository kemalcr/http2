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

    # Match HTTP::Server::Response's initial state and install the HTTP/2
    # body directly. The default HTTP/1 output would be discarded unused.
    def initialize(@stream : Stream, @head : Bool, pool : BufferPool? = nil)
      @io = IO::Memory.new(0)
      @version = "HTTP/2.0"
      @headers = HTTP::Headers.new
      @status = HTTP::Status::OK
      @wrote_headers = false
      body = Body.new(@io, @stream, @head, pool)
      @original_output = body
      @output = body
      body.response = self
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

    # HTTP::Headers#each wraps every single value in a new Array. Use a
    # one-element tuple for those fields and retain repeated values in order.
    private def each_response_field(headers : HTTP::Headers, &)
      headers.@hash.each do |key, value|
        yield key.name, value.is_a?(String) ? {value} : value
      end
    end

    private def mark_headers_written
      @wrote_headers = true
    end

    private class Body
      # IO::Buffered uses @buffer_size both as allocation size and as the
      # threshold for publishing a write. Grow before a small buffer would
      # cause an early flush, leaving the configured threshold observable.
      # One byte of headroom keeps writes at each threshold buffered.
      private BUFFER_SIZES = {129, 1025, 4097}
      @full_size : Int32?

      private POOLED_SIZE = 32_768

      # A shallow copy could still use the buffer after the original closes.
      def dup
        @pool = nil
        super
      end

      private def allocate_buffer(size)
        if size == POOLED_SIZE && (pool = @pool)
          buffer = pool.take(size) || Bytes.new(size)
          @pooled = true
          buffer
        else
          Bytes.new(size)
        end
      end

      private def out_buffer
        @out_buffer ||= allocate_buffer(@buffer_size).to_unsafe
      end

      private def release_buffer
        # Only the full-sized allocation is eligible. Direct writes
        # borrow the caller's slice without installing it in @out_buffer.
        return unless @pooled
        buffer = Bytes.new(@out_buffer, @buffer_size)
        @out_buffer = Pointer(UInt8).null
        @pooled = false
        @released = true
        @pool.try &.recycle(buffer)
      ensure
        @pool = nil
      end

      def buffer_size : Int32
        @full_size || super
      end

      def buffer_size=(value)
        return value if @full_size == value
        # IO::Buffered normally enforces this using the buffer pointer.
        if @released && value != buffer_size
          raise ArgumentError.new("Cannot change buffer_size after buffers have been allocated")
        end
        super
      end

      def write(slice : Bytes) : Nil
        prepare_buffer(slice.size)
        super
      end

      def write_byte(byte : UInt8) : Nil
        prepare_buffer(1)
        super
      end

      private def prepare_buffer(count)
        return if count.zero? || sync? || closed?
        if limit = @full_size
          return if fits_buffer?(count, @buffer_size)
          # Large writes bypass the buffer, except for a possible tail
          # when the output is configured to flush on newline.
          return if count >= limit && !flush_on_newline?
          capacity = next_capacity(count, limit)
          buffer = allocate_buffer(capacity)
          @out_buffer.copy_to(buffer.to_unsafe, @out_count) if @out_count > 0
          @out_buffer = buffer.to_unsafe
          @buffer_size = capacity
          @full_size = nil if capacity == limit
        elsif @out_buffer.null?
          capacity = next_capacity(count, @buffer_size)
          return if @buffer_size <= capacity
          @full_size = @buffer_size
          @buffer_size = capacity
        end
      end

      private def next_capacity(count, limit)
        BUFFER_SIZES.each do |capacity|
          return limit if capacity >= limit
          return capacity if fits_buffer?(count, capacity)
        end
        limit
      end

      # IO::Buffered writes a single full block directly, but allows
      # multiple smaller writes to fill the last byte of a block.
      private def fits_buffer?(count, capacity)
        count < capacity && count <= capacity - @out_count
      end
    end
  end
end
