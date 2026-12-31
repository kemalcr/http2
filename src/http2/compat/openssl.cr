# OpenSSL owns the new read BIO after SSL_set0_rbio. Crystal's original
# BIO remains the write BIO and retains the underlying socket.
lib LibKemalTLS
  fun memory = BIO_s_mem : LibCrypto::BioMethod*
  fun write = BIO_write(LibCrypto::Bio*, UInt8*, Int32) : Int32
  fun set_input = SSL_set0_rbio(LibSSL::SSL, LibCrypto::Bio*)
  fun clear_errors = ERR_clear_error
end

module Kemal::HTTP2
  # Only the connection fiber calls OpenSSL. A helper reads encrypted bytes
  # from TCP so a slow peer cannot hold SSL_read open during a response.
  class Transport
    # Keep the length-prefixed server list alive for the entire handshake.
    # Crystal 1.12 passes a fixed length of two to SSL_select_next_proto.
    # Setting our own list also explicitly negotiates HTTP/1.1 when offered.
    private ALPN = "\x02h2\x08http/1.1"

    def self.validate(tls : OpenSSL::SSL::Context::Server) : Nil
      {% if LibSSL::Options.has_constant?(:ENABLE_KTLS) %}
        ktls = LibSSL::Options::ENABLE_KTLS
        if ktls.value != 0 && tls.options.includes?(ktls)
          raise ArgumentError.new("http2 requires userspace TLS")
        end
      {% end %}
    end

    def self.configure(tls : OpenSSL::SSL::Context::Server)
      # RFC 9113 §9.2. Apply to the dedicated listener before ALPN. Only
      # add restrictions so a TLS 1.3-only context stays TLS 1.3-only.
      required = LibSSL::Options.flags(NO_SSL_V3, NO_TLS_V1, NO_TLS_V1_1, NO_COMPRESSION)
      {% if LibSSL::Options.has_constant?(:NO_RENEGOTIATION) %}
        required |= LibSSL::Options::NO_RENEGOTIATION
      {% end %}
      tls.add_options(required)
      LibSSL.ssl_ctx_set_alpn_select_cb(tls, ->(_ssl, output, length, input, size, _data) {
        result = LibSSL.ssl_select_next_proto(output, length, ALPN.to_unsafe, ALPN.bytesize, input, size)
        result == LibSSL::OPENSSL_NPN_NEGOTIATED ? LibSSL::SSL_TLSEXT_ERR_OK : LibSSL::SSL_TLSEXT_ERR_ALERT_FATAL
      }, nil)
    end

    getter raw : IO
    @input : LibCrypto::Bio*

    # Interrupt a pending handshake through the underlying IO. Only the
    # connection fiber may call SSL_accept or SSL_shutdown on the TLS object.
    def self.underlying(socket : OpenSSL::SSL::Socket::Server) : IO
      {% if compare_versions(Crystal::VERSION, "1.20.0") >= 0 %}
        socket.@bio.to_reference.io
      {% else %}
        socket.@bio.io
      {% end %}
    end

    # OpenSSL reads directly from the TCP socket during the handshake.
    # Avoid allocating a second input buffer before ALPN selects a protocol.
    # The HTTP/2 reader supplies its own buffers. Restore the original mode
    # for the standard HTTP/1.1 processor, including clients without ALPN.
    def self.accept(socket : OpenSSL::SSL::Socket::Server, raw : IO?) : Nil
      buffered = raw if raw.is_a?(Socket) && raw.read_buffering?
      buffered.read_buffering = false if buffered
      socket.accept
      buffered.read_buffering = true if buffered && socket.alpn_protocol != "h2"
    end

    def initialize(@socket : OpenSSL::SSL::Socket::Server)
      @raw = Transport.underlying(@socket)
      {% if flag?(:linux) %}
        # Avoid waiting for a delayed ACK between small writes on
        # sibling streams. Keep batching frames in the TLS wrapper.
        if tcp = @raw.as?(TCPSocket)
          tcp.tcp_nodelay = true
        end
      {% end %}
      # Only writes use the TLS wrapper after the BIO switch. Batch small
      # frames and let large frames bypass the wrapper's output buffer.
      @socket.buffer_size = 4096 if @socket.buffer_size > 4096
      @input = LibCrypto.BIO_new(LibKemalTLS.memory)
      raise IO::Error.new("Failed to create TLS input buffer") if @input.null?
      LibKemalTLS.set_input(@socket.@ssl, @input)
    end

    def receive(input : SocketInput, &)
      raise IO::EOFError.new unless receive?(input) { |bytes| yield bytes }
    end

    # :nodoc:
    # A peer can send close_notify in the same read as its last DATA or
    # GOAWAY. Deliver the plaintext first and report orderly EOF as false.
    def receive?(input : SocketInput, &) : Bool
      # The memory BIO copies the ciphertext before SSL_read writes to the
      # same storage. A short read can complete a much larger TLS record.
      buffer = input.buffer
      raise ArgumentError.new("Expected a writable socket buffer") if buffer.read_only?
      receive(input.buffer[0, input.size], buffer) { |bytes| yield bytes }
    end

    # Callers passing a borrowed slice retain its contents.
    def receive(encrypted : Bytes, &)
      raise IO::EOFError.new unless receive(encrypted, Bytes.new(16_384)) { |bytes| yield bytes }
    end

    private def receive(encrypted, buffer, &)
      unless LibKemalTLS.write(@input, encrypted, encrypted.size) == encrypted.size
        raise IO::Error.new("Failed to buffer TLS record")
      end
      loop do
        LibKemalTLS.clear_errors
        n = LibSSL.ssl_read(@socket.@ssl, buffer, buffer.size)
        if n > 0
          yield buffer[0, n]
        else
          case LibSSL.ssl_get_error(@socket.@ssl, n)
          when .want_read?   then return true
          when .zero_return? then return false
          else                    raise IO::Error.new("TLS read failed")
          end
        end
      end
    end
  end
end
