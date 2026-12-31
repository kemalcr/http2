require "spec"
require "../src/http2"

private class ListenerHandler
  include HTTP::Handler

  getter release = Channel(Nil).new(1)

  def call(context : HTTP::Server::Context)
    case context.request.path
    when "/copy"
      context.response.print context.request.body.not_nil!.gets_to_end
      return
    when "/prefix"
      context.response.write_byte(context.request.body.not_nil!.read_byte.not_nil!)
      # Middleware can replace the request body after inspecting a prefix.
      context.request.body = ""
      return
    when "/pause"
      context.response.content_length = 6
      context.response.print "abc"
      context.response.flush
      select
      when release.receive
        context.response.print "def"
      when timeout(3.seconds)
        raise "Timed out waiting for shutdown"
      end
      return
    when "/upgrade"
      context.response.status_code = 101
      context.response.headers["Connection"] = "Upgrade"
      context.response.headers["Upgrade"] = "test"
      context.response.upgrade { |io| io.read_byte }
      return
    end
    context.response.print "ok"
    if context.request.path == "/client-error"
      context.response.close
      raise HTTP::Server::ClientError.new("simulated client error")
    end
  end
end

private def wait_for_listener(&)
  deadline = Kemal::HTTP2.now + 2.seconds
  until yield
    fail "Listener did not reach the expected state" if Kemal::HTTP2.now >= deadline
    sleep 5.milliseconds
  end
end

private def with_listener(handshake_timeout = 10.seconds, *, tls = true, **options, &)
  server = Kemal::HTTP2::Server.new(ListenerHandler.new, **options,
    max_connections: 1, handshake_timeout: handshake_timeout)
  address = if tls
              server.bind_tls("127.0.0.1", 0, OpenSSL::SSL::Context::Server.new)
            else
              server.bind_tcp("127.0.0.1", 0)
            end
  with_running_listener(server) { yield server, address }
end

private def with_running_listener(server, &)
  stopped = Channel(Nil).new(1)
  spawn do
    begin
      server.listen
    ensure
      stopped.send(nil)
    end
  end
  begin
    yield
  ensure
    server.close unless server.closed?
    select
    when stopped.receive
    when timeout(2.seconds)
      fail "Listener shutdown stalled"
    end
  end
end

private def start_upgrade(socket)
  socket.read_timeout = 2.seconds
  socket << "GET /upgrade HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: test\r\n\r\n"
  socket.flush
  socket.gets.not_nil!.should start_with("HTTP/1.1 101")
  until socket.gets.not_nil!.empty?
  end
end

# The stdlib raises a plain exception for an unknown address family.
private class UnknownPeerSocket < TCPSocket
  @known = false

  def remote_address : Socket::IPAddress
    return super if @known
    @known = true
    raise "Unsupported family type"
  end
end

private class QueuedServer
  include Socket::Server
  getter queue = Channel(IO).new(2)
  # Needed by OpenSSL::SSL::Server when the whole suite is compiled together.
  getter local_address = Socket::IPAddress.new("127.0.0.1", 0)

  def accept : IO
    queue.receive
  end

  def accept? : IO?
    queue.receive?
  end

  def close : Nil
    queue.close
  end

  def closed? : Bool
    queue.closed?
  end
end

describe Kemal::HTTP2::Server do
  it "drops cached upload rings on shutdown and ignores late returns" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new)
    pool = server.upload_pool
    pool.recycle(Bytes.new(16_384))
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    stream.start_dispatch(receive_body: true, pool: pool)
    stream.input.not_nil!.push(Bytes.new(32_768))
    server.close
    pool.take(16_384).should be_nil
    stream.done
    pool.take(32_768).should be_nil
  end

  it "bounds connections, handlers and fallback I/O by default" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new)
    server.max_connections.should eq(256)
    server.max_handlers.should eq(128)
    server.fallback_timeout.should eq(60.seconds)
    128.times { server.reserve_handler.should be_true }
    server.reserve_handler.should be_false
    server.active_handlers.should eq(128)
    server.release_handler
    server.reserve_handler.should be_true
    128.times { server.release_handler }
    server.active_handlers.should eq(0)
  end

  it "allows individual limits to be disabled explicitly" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_handlers: nil)
    server.max_handlers.should be_nil
    server.max_connections.should eq(256)
    server.fallback_timeout.should eq(60.seconds)
    129.times { server.reserve_handler.should be_true }
    129.times { server.release_handler }

    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: nil, fallback_timeout: nil)
    server.max_connections.should be_nil
    server.fallback_timeout.should be_nil
    server.max_handlers.should eq(128)
  end

  it "validates connection and stream limits" do
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_handlers: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_streams: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, handshake_timeout: 0.seconds) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, fallback_timeout: 0.seconds) }
  end

  it "leaves room for other addresses unless told otherwise" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new)
    server.max_client_connections.should eq(192)
    server.max_client_handlers.should eq(100)
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 1, max_handlers: 40, max_streams: 10)
    server.max_client_connections.should eq(1)
    server.max_client_handlers.should eq(30)
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: nil, max_handlers: nil)
    server.max_client_connections.should be_nil
    server.max_client_handlers.should be_nil
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_client_connections: nil, max_client_handlers: 5)
    server.max_client_connections.should be_nil
    server.max_client_handlers.should eq(5)
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_client_connections: 0) }
    expect_raises(ArgumentError) { Kemal::HTTP2::Server.new(ListenerHandler.new, max_client_handlers: 0) }
  end

  it "identifies clients by IPv4 address or IPv6 network" do
    {
      "192.0.2.1"            => "192.0.2.1",
      "::ffff:192.0.2.1"     => "192.0.2.1",
      "2001:db8:1:2:3:4:5:6" => "2001:db8:1:2::/64",
      "2001:db8:1:2:ffff::9" => "2001:db8:1:2::/64",
      "2001:db8:1:3::1"      => "2001:db8:1:3::/64",
      "::1"                  => "0:0:0:0::/64",
    }.each { |address, key| Kemal::HTTP2::Server.client_key(address).should eq(key) }
  end

  it "keeps accepting when a peer address cannot be read" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new)
    accepted = QueuedServer.new
    server.bind(accepted)
    TCPServer.open("127.0.0.1", 0) do |peers|
      with_running_listener(server) do
        2.times do
          accepted.queue.send(UnknownPeerSocket.new("127.0.0.1", peers.local_address.port))
          peers.accept do |peer|
            peer.read_timeout = 2.seconds
            peer << "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            peer.flush
            HTTP::Client::Response.from_io(peer).body.should eq("ok")
          end
        end
      end
    end
  end

  it "limits connections per address and frees them on close" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 4, max_client_connections: 1)
    address = server.bind_tcp("127.0.0.1", 0)
    with_running_listener(server) do
      2.times do |round|
        TCPSocket.open(address.address, address.port) do |held|
          wait_for_listener { server.active_connections == 1 }
          TCPSocket.open(address.address, address.port) do |extra|
            extra.read_timeout = 2.seconds
            extra.read_byte.should be_nil
          end
          server.stats.rejected_connections.should eq(round + 1)
          held << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          held.flush
          HTTP::Client::Response.from_io(held).body.should eq("ok")
        end
        wait_for_listener { server.active_connections.zero? }
        server.@clients.should be_empty
      end
    end
  end

  it "limits handlers per address across connections" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_handlers: 4, max_client_handlers: 1)
    address = server.bind_tcp("127.0.0.1", 0)
    with_running_listener(server) do
      TCPSocket.open(address.address, address.port) do |upgraded|
        start_upgrade(upgraded)
        TCPSocket.open(address.address, address.port) do |extra|
          extra.read_timeout = 2.seconds
          extra << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          extra.flush
          HTTP::Client::Response.from_io(extra).status_code.should eq(503)
        end
        # Another address still gets a slot.
        other = Kemal::HTTP2::Server::Client.new("192.0.2.1")
        server.reserve_handler(other).should be_true
        server.release_handler(other)
        server.stats.rejected_http1_requests.should eq(1)
      end
      wait_for_listener { server.active_connections.zero? }
      server.active_handlers.should eq(0)
      server.@clients.should be_empty
    end
  end

  it "keeps counting a handler after its connection closes" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_client_handlers: 1)
    client = server.@clients["192.0.2.1"] = Kemal::HTTP2::Server::Client.new("192.0.2.1")
    server.reserve_handler(client).should be_true
    server.reserve_handler(client).should be_false
    server.@clients.should_not be_empty
    server.release_handler(client)
    server.@clients.should be_empty
    server.active_handlers.should eq(0)
  end

  it "checks byte limits before advertising settings or parsing requests" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new)
    server.max_headers_size = 1024
    server.max_request_line_size = 512
    [-1, Int32::MAX].each do |size|
      expect_raises(ArgumentError, "max_headers_size") { server.max_headers_size = size }
      expect_raises(ArgumentError, "max_request_line_size") { server.max_request_line_size = size }
    end
    server.max_headers_size.should eq(1024)
    server.max_request_line_size.should eq(512)

    [0, Int32::MAX - 1].each do |size|
      server.max_headers_size = size
      server.max_request_line_size = size
      server.max_headers_size.should eq(size)
      server.max_request_line_size.should eq(size)
    end
  end

  it "applies listener TLS options without relaxing a TLS 1.3-only policy" do
    tls = OpenSSL::SSL::Context::Server.new
    required = LibSSL::Options.flags(NO_SSL_V3, NO_TLS_V1, NO_TLS_V1_1, NO_COMPRESSION)
    {% if LibSSL::Options.has_constant?(:NO_RENEGOTIATION) %}
      required |= LibSSL::Options::NO_RENEGOTIATION
    {% end %}
    tls.remove_options(required)
    tls.add_options(LibSSL::Options::NO_TLS_V1_2)
    Kemal::HTTP2::Transport.configure(tls)
    tls.options.includes?(required | LibSSL::Options::NO_TLS_V1_2).should be_true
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
        server.stats.rejected_connections.should eq(1)
        server.close
        held.read_timeout = 1.second
        held.read_byte.should be_nil
        wait_for_listener { server.active_connections.zero? }
        server.pending_handshakes.should eq(0)
        server.stats.handshake_failures.should eq(0)
      end
    end
  end

  it "shares connection slots across TLS and plain listeners on different ports" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_connections: 1)
    tls = server.bind_tls("127.0.0.1", 0, OpenSSL::SSL::Context::Server.new)
    plain = server.bind_tcp("127.0.0.1", 0)
    with_running_listener(server) do
      TCPSocket.open(tls.address, tls.port) do
        wait_for_listener { server.pending_handshakes == 1 }
        TCPSocket.open(plain.address, plain.port) do |extra|
          extra.read_timeout = 2.seconds
          extra.read_byte.should be_nil
        end
        server.stats.rejected_connections.should eq(1)
        server.stats.rejected_http1_requests.should eq(0)
      end
      wait_for_listener { server.active_connections.zero? }
      server.stats.handshake_failures.should eq(1)
      TCPSocket.open(plain.address, plain.port) do |socket|
        socket.read_timeout = 2.seconds
        socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
        socket.flush
        HTTP::Client::Response.from_io(socket).body.should eq("ok")
        TCPSocket.open(tls.address, tls.port) do |extra|
          extra.read_timeout = 2.seconds
          extra.read_byte.should be_nil
        end
        server.stats.rejected_connections.should eq(2)
        server.stats.handshake_failures.should eq(1)
        server.pending_handshakes.should eq(0)
      end
    end
    server.active_connections.should eq(0)
    server.stats.completed_requests.should eq(1)
  end

  it "answers malformed HTTP/1.1 requests instead of raising on the connection fiber" do
    with_listener(tls: false) do |server, address|
      heads = ["-1", "x", "1\r\nContent-Length: 2"].map { |length| "POST / HTTP/1.1\r\nContent-Length: #{length}\r\n" }
      # Older parsers pass any method to the application.
      {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
        heads << "G@T / HTTP/1.1\r\n"
      {% end %}
      heads.each do |head|
        TCPSocket.open(address.address, address.port) do |socket|
          socket.read_timeout = 2.seconds
          # A pipelined request must not run after the malformed one.
          socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n" << head << "Host: localhost\r\n\r\n" \
                                                                           "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          socket.flush
          HTTP::Client::Response.from_io(socket).body.should eq("ok")
          HTTP::Client::Response.from_io(socket).status_code.should eq(400)
          socket.read_byte.should be_nil
        end
        wait_for_listener { server.active_connections.zero? }
      end
      server.stats.completed_requests.should eq(heads.size)
    end
  end

  it "reuses HTTP/1.1 connections and wakes an idle reader on shutdown" do
    with_listener(tls: false) do |server, address|
      before = server.stats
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
        before.completed_requests.should eq(0)
        server.stats.completed_requests.should eq(2)
      end
    end
  end

  it "announces HTTP/1.1 closure when a handler leaves part of the original body unread" do
    ["Content-Length: 3\r\n\r\nabc", "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n"].each do |body|
      with_listener(tls: false, max_handlers: 1) do |server, address|
        TCPSocket.open(address.address, address.port) do |socket|
          socket.read_timeout = 2.seconds
          socket << "POST /copy HTTP/1.1\r\nHost: localhost\r\n" << body
          socket.flush
          full = HTTP::Client::Response.from_io(socket)
          full.body.should eq("abc")
          full.headers["Connection"].should eq("keep-alive")

          socket << "POST /prefix HTTP/1.1\r\nHost: localhost\r\n" << body
          socket.flush
          partial = HTTP::Client::Response.from_io(socket)
          partial.body.should eq("a")
          partial.headers["Connection"].should eq("close")
          socket.read_byte.should be_nil
        end
        wait_for_listener { server.active_connections.zero? }
        server.active_handlers.should eq(0)
        server.stats.completed_requests.should eq(2)
      end
    end
  end

  it "returns a handler slot when the HTTP/1.1 processor recovers from a client error" do
    with_listener(tls: false, max_handlers: 1) do |server, address|
      TCPSocket.open(address.address, address.port) do |socket|
        socket.read_timeout = 2.seconds
        ["/client-error", "/"].each do |path|
          socket << "GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n"
          socket.flush
          response = HTTP::Client::Response.from_io(socket)
          response.status_code.should eq(200)
          response.body.should eq("ok")
        end
      end
      wait_for_listener { server.active_connections.zero? }
      server.active_handlers.should eq(0)
      server.stats.completed_requests.should eq(2)
      server.stats.rejected_http1_requests.should eq(0)
    end
  end

  it "drains the active HTTP/1.1 response without admitting the rest of a pipeline" do
    handler = ListenerHandler.new
    server = Kemal::HTTP2::Server.new(handler, max_handlers: 1)
    address = server.bind_tcp("127.0.0.1", 0)
    with_running_listener(server) do
      TCPSocket.open(address.address, address.port) do |socket|
        socket.read_timeout = 2.seconds
        socket << "POST /copy HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\n\r\none" \
                  "POST /copy HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" \
                  "1\r\nt\r\n2\r\nwo\r\n0\r\n\r\n" \
                  "GET /pause HTTP/1.1\r\nHost: localhost\r\n\r\n" \
                  "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
        socket.flush
        HTTP::Client::Response.from_io(socket).body.should eq("one")
        HTTP::Client::Response.from_io(socket).body.should eq("two")
        wait_for_listener do
          stats = server.stats
          stats.active_handlers == 1 && stats.completed_requests == 2
        end
        server.close
        handler.release.send(nil)
        HTTP::Client::Response.from_io(socket).body.should eq("abcdef")
        socket.read_byte.should be_nil
      end
      wait_for_listener { server.active_connections.zero? }
      server.active_handlers.should eq(0)
      server.stats.completed_requests.should eq(3)
      server.stats.rejected_http1_requests.should eq(0)
    end
  end

  it "holds the HTTP/1.1 handler slot through an upgrade" do
    with_listener(tls: false) do |server, address|
      TCPSocket.open(address.address, address.port) do |socket|
        start_upgrade(socket)
        server.active_handlers.should eq(1)
        server.stats.completed_requests.should eq(0)
        socket << "x"
        socket.flush
        socket.read_byte.should be_nil
        wait_for_listener { server.active_handlers.zero? }
        server.stats.completed_requests.should eq(1)
      end
    end
  end

  it "accounts for an upgraded connection when another port accepts a request" do
    server = Kemal::HTTP2::Server.new(ListenerHandler.new, max_handlers: 1)
    first = server.bind_tcp("127.0.0.1", 0)
    second = server.bind_tcp("127.0.0.1", 0)
    with_running_listener(server) do
      TCPSocket.open(first.address, first.port) do |upgraded|
        start_upgrade(upgraded)
        TCPSocket.open(second.address, second.port) do |client|
          client.read_timeout = 2.seconds
          client << "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 8\r\nExpect: 100-continue\r\n\r\n"
          client.flush
          response = HTTP::Client::Response.from_io(client)
          response.status_code.should eq(503)
          response.headers["Connection"].should eq("close")
          response.body.should be_empty
          client.read_byte.should be_nil
        end
        stats = server.stats
        stats.rejected_http1_requests.should eq(1)
        stats.rejected_connections.should eq(0)
        stats.active_handlers.should eq(1)
        stats.completed_requests.should eq(0)
      end
      wait_for_listener { server.active_handlers.zero? }
      TCPSocket.open(second.address, second.port) do |client|
        client.read_timeout = 2.seconds
        client << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
        client.flush
        HTTP::Client::Response.from_io(client).body.should eq("ok")
      end
    end
    server.stats.completed_requests.should eq(2)
  end

  it "applies the fallback timeout to an idle upgraded connection" do
    with_listener(tls: false, fallback_timeout: 250.milliseconds) do |server, address|
      TCPSocket.open(address.address, address.port) do |socket|
        start_upgrade(socket)
        socket.read_byte.should be_nil
        wait_for_listener { server.active_connections.zero? }
        server.active_handlers.should eq(0)
        server.stats.completed_requests.should eq(1)
        server.stats.idle_timeouts.should eq(0)
      end
    end
  end

  it "reclaims an idle HTTP/1.1 connection and admits a new request" do
    with_listener(tls: false, fallback_timeout: 250.milliseconds) do |server, address|
      2.times do
        TCPSocket.open(address.address, address.port) do |socket|
          socket.read_timeout = 2.seconds
          socket << "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
          socket.flush
          HTTP::Client::Response.from_io(socket).body.should eq("ok")
          socket.read_byte.should be_nil
          wait_for_listener { server.active_connections.zero? }
          server.active_handlers.should eq(0)
        end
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
      server.stats.handshake_failures.should eq(2)
      server.stats.completed_requests.should eq(0)
    end
  end
end
