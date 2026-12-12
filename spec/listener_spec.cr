require "spec"
require "../src/kemal-http2"

private class ListenerHandler
  include HTTP::Handler

  def call(context : HTTP::Server::Context)
    context.response.print "ok"
  end
end

private def wait_for_listener(&)
  deadline = Kemal::HTTP2.now + 2.seconds
  until yield
    fail "Listener did not reach the expected state" if Kemal::HTTP2.now >= deadline
    sleep 5.milliseconds
  end
end

private def with_listener(handshake_timeout = 10.seconds, *, tls = true, &)
  server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 1, handshake_timeout: handshake_timeout)
  address = if tls
              server.bind_tls("127.0.0.1", 0, OpenSSL::SSL::Context::Server.new)
            else
              server.bind_tcp("127.0.0.1", 0)
            end
  stopped = Channel(Nil).new(1)
  spawn do
    begin
      server.listen
    ensure
      stopped.send(nil)
    end
  end
  begin
    yield server, address
  ensure
    server.close unless server.closed?
    select
    when stopped.receive
    when timeout(2.seconds)
      fail "Listener shutdown stalled"
    end
  end
end

describe Kemal::HTTP2::Server do
  it "validates connection and stream limits" do
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_streams: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, handshake_timeout: 0.seconds) }
  end

  it "reserves a connection slot before TLS and interrupts the handshake on stop" do
    with_listener do |server, address|
      TCPSocket.open(address.address, address.port) do |held|
        wait_for_listener { server.pending_handshakes == 1 }
        server.active_connections.should eq(1)
        server.active_sessions.should eq(0)
        TCPSocket.open(address.address, address.port) do |extra|
          extra.read_timeout = 1.second
          extra.read_byte.should be_nil
        end
        server.active_connections.should eq(1)
        server.close
        held.read_timeout = 1.second
        held.read_byte.should be_nil
        wait_for_listener { server.active_connections.zero? }
        server.pending_handshakes.should eq(0)
      end
    end
  end

  it "reuses HTTP/1.1 connections and wakes an idle reader on shutdown" do
    with_listener(tls: false) do |server, address|
      TCPSocket.open(address.address, address.port) do |socket|
        socket.read_timeout = 2.seconds
        2.times do
          socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          socket.flush
          response = HTTP::Client::Response.from_io(socket)
          response.status_code.should eq(200)
          response.body.should eq("ok")
          server.active_connections.should eq(1)
        end
        server.close
        socket.read_byte.should be_nil
        wait_for_listener { server.active_connections.zero? }
      end
    end
  end

  it "returns the slot after a handshake timeout" do
    with_listener(250.milliseconds) do |server, address|
      2.times do
        TCPSocket.open(address.address, address.port) do |socket|
          wait_for_listener { server.pending_handshakes == 1 }
          socket.read_timeout = 2.seconds
          socket.read_byte.should be_nil
          wait_for_listener { server.active_connections.zero? }
        end
      end
    end
  end
end
