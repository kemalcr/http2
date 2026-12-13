require "spec"
require "../src/kemal-http2"

private def check_buffers(server, cert, protocol, buffered)
  client = OpenSSL::SSL::Context::Client.new
  client.ca_certificates = cert
  client.alpn_protocol = protocol if protocol
  TCPServer.open("127.0.0.1", 0) do |listener|
    TCPSocket.open("127.0.0.1", listener.local_address.port) do |peer|
      peer.read_timeout = 3.seconds
      raw = listener.accept
      raw.read_timeout = 3.seconds
      result = Channel(UInt8 | Nil | Exception).new(1)
      spawn do
        begin
          tls = OpenSSL::SSL::Socket::Client.new(peer, client, sync_close: true, hostname: "localhost")
          byte = tls.read_byte
          tls.close
          result.send(byte)
        rescue ex
          result.send(ex)
        end
      end
      socket = OpenSSL::SSL::Socket::Server.new(raw, server, sync_close: true, accept: false)
      # Crystal 1.12 changes the raw socket's mode in the TLS constructor.
      # Exercise both possible settings at the point the adapter takes over.
      raw.read_buffering = buffered
      raw.tcp_nodelay = false
      original = socket.buffer_size
      Kemal::HTTP2::Transport.accept(socket, raw)
      begin
        socket.alpn_protocol.should eq(protocol)
        if protocol == "h2"
          Kemal::HTTP2::Transport.new(socket)
          raw.tcp_nodelay?.should eq({{ flag?(:linux) }})
          raw.read_buffering?.should be_false
          socket.buffer_size.should eq(4096)
        else
          raw.tcp_nodelay?.should be_false
          raw.read_buffering?.should eq(buffered)
          socket.buffer_size.should eq(original)
        end
        socket.write_byte(42_u8)
        socket.flush
      ensure
        socket.close
      end
      received = result.receive
      raise received if received.is_a?(Exception)
      received.should eq(42_u8)
    end
  end
end

describe Kemal::HTTP2::Transport do
  it "tunes TCP only for HTTP/2 and preserves fallback settings with and without ALPN" do
    File.tempfile("kemal-cert") do |cert|
      File.tempfile("kemal-key") do |key|
        args = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                "-keyout", key.path, "-out", cert.path]
        Process.run("openssl", args).success?.should be_true
        server = OpenSSL::SSL::Context::Server.new
        server.certificate_chain = cert.path
        server.private_key = key.path
        Kemal::HTTP2::Transport.configure(server)
        check_buffers(server, cert.path, "h2", true)
        check_buffers(server, cert.path, "http/1.1", true)
        check_buffers(server, cert.path, nil, true)
        check_buffers(server, cert.path, nil, false)
      ensure
        key.delete
      end
    ensure
      cert.delete
    end
  end
end
