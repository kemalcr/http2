require "spec"
require "../src/http2"

private class DeadlineHandler
  include HTTP::Handler

  def call(context : HTTP::Server::Context)
    context.response.print "ok"
  end
end

private def with_certificate(&)
  File.tempfile("kemal-cert") do |cert|
    File.tempfile("kemal-key") do |key|
      args = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
              "-subj", "/CN=localhost", "-keyout", key.path, "-out", cert.path]
      Process.run("openssl", args).success?.should be_true
      tls = OpenSSL::SSL::Context::Server.new
      tls.certificate_chain = cert.path
      tls.private_key = key.path
      Kemal::HTTP2::Transport.configure(tls)
      yield tls
    ensure
      key.delete
    end
  ensure
    cert.delete
  end
end

private def with_server(tls = nil, **options, &)
  server = Kemal::HTTP2::Server.new(DeadlineHandler.new, **options)
  address = tls ? server.bind_tls("127.0.0.1", 0, tls) : server.bind_tcp("127.0.0.1", 0)
  stopped = Channel(Nil).new(1)
  spawn do
    server.listen
  ensure
    stopped.send(nil)
  end
  begin
    TCPSocket.open(address.address, address.port) do |socket|
      socket.sync = true
      yield server, socket
    end
  ensure
    server.close unless server.closed?
    stopped.receive
  end
end

# Send a byte well within every socket timeout until the server hangs up.
private def drip(io, server, &) : Time::Span
  start = Kemal::HTTP2.now
  until server.active_connections.zero?
    fail "Slow peer kept its connection" if Kemal::HTTP2.now - start > 4.seconds
    begin
      yield io
    rescue IO::Error | OpenSSL::SSL::Error
    end
    sleep 50.milliseconds
  end
  Kemal::HTTP2.now - start
end

private def wait_until_accepted(server)
  until server.active_connections == 1
    sleep 5.milliseconds
  end
end

describe "Kemal::HTTP2::Server deadlines" do
  it "requires a positive header deadline" do
    Kemal::HTTP2::Server.new(DeadlineHandler.new).headers_timeout.should eq(30.seconds)
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(DeadlineHandler.new, headers_timeout: 0.seconds) }
  end

  it "bounds a TLS handshake that keeps making progress" do
    with_server(OpenSSL::SSL::Context::Server.new, handshake_timeout: 300.milliseconds) do |server, socket|
      wait_until_accepted(server)
      # The start of a ClientHello spanning a full 8 KiB record.
      socket.write(Bytes[0x16, 3, 1, 0x20, 0, 1, 0, 0x1f, 0xfc, 3, 3])
      drip(socket, server, &.write_byte(0_u8)).should be >= 200.milliseconds
      server.stats.handshake_failures.should eq(1)
      server.pending_handshakes.should eq(0)
    end
  end

  it "bounds an HTTP/1.1 request head on new and reused connections" do
    [0, 1].each do |requests|
      with_server(fallback_timeout: 300.milliseconds, headers_timeout: 200.milliseconds) do |server, socket|
        wait_until_accepted(server)
        requests.times do
          socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          HTTP::Client::Response.from_io(socket).body.should eq("ok")
        end
        socket << "GET / HTTP/1.1\r\nHost: localhost\r\nX-Slow: "
        drip(socket, server, &.write_byte(97_u8)).should be >= 400.milliseconds
        server.stats.header_timeouts.should eq(1)
        server.stats.completed_requests.should eq(requests)
      end
    end
  end

  it "leaves an active HTTP/1.1 connection open past the deadline" do
    with_server(fallback_timeout: 300.milliseconds, headers_timeout: 200.milliseconds) do |server, socket|
      wait_until_accepted(server)
      8.times do
        socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
        HTTP::Client::Response.from_io(socket).body.should eq("ok")
        sleep 100.milliseconds
      end
      server.stats.header_timeouts.should eq(0)
    end
  end
end
