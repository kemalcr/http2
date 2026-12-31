require "spec"
require "../src/http2"

private class TimedListener < Kemal::HTTP2::Server
  def serve_socket(socket)
    dispatch(socket)
  end
end

private class TimedSocket < OpenSSL::SSL::Socket::Server
  getter handshake : Tuple(Time::Span?, Time::Span?)?

  def accept : Nil
    @handshake = {read_timeout, write_timeout}
    super
  end
end

private def check_timeouts(context, cert)
  server = TimedListener.new(HTTP::ErrorHandler.new)
  client = OpenSSL::SSL::Context::Client.new
  client.ca_certificates = cert
  client.alpn_protocol = "h2"
  TCPServer.open("127.0.0.1", 0) do |listener|
    TCPSocket.open("127.0.0.1", listener.local_address.port) do |peer|
      peer.read_timeout = 3.seconds
      raw = listener.accept
      socket = TimedSocket.new(raw, context, sync_close: true, accept: false)
      socket.read_timeout = 4.seconds
      socket.write_timeout = 5.seconds
      server.serve_socket(socket)
      tls = OpenSSL::SSL::Socket::Client.new(peer, client, sync_close: true, hostname: "localhost")
      begin
        tls.read_byte.should_not be_nil # Initial HTTP/2 SETTINGS
        socket.handshake.should eq({4.seconds, 5.seconds})
        {raw.read_timeout, raw.write_timeout}.should eq({4.seconds, 5.seconds})
      ensure
        tls.close
      end
    end
  end
end

private def with_transport(server, cert, protocol, buffered, payload = Bytes.empty, &)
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
          unless payload.empty?
            tls.write(payload)
            tls.flush
          end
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
        yield socket, raw, original
      ensure
        socket.close
      end
      received = result.receive
      raise received if received.is_a?(Exception)
      received
    end
  end
end

private def check_fragmented_input(server, cert)
  payload = Bytes.new(32_769) { |i| (i % 251).to_u8 }
  first = with_transport(server, cert, "h2", true, payload) do |socket, raw|
    transport = Kemal::HTTP2::Transport.new(socket)
    received = IO::Memory.new
    expect_raises(ArgumentError) do
      transport.receive(Kemal::HTTP2::SocketInput.new("x".to_slice, 1)) { }
    end
    prefix = Bytes.new(1)
    raw.read_fully(prefix)
    original = prefix.dup
    transport.receive(prefix) { fail "A single record byte produced plaintext" }
    prefix.should eq(original)
    # Split records across multiple socket reads. The unused tail must stay
    # out of the BIO, but a short final read can unlock a full TLS record.
    buffer = Bytes.new(4096, 0xff_u8)
    while received.size < payload.size
      count = raw.read(buffer[0, 997])
      count.should be > 0
      transport.receive(Kemal::HTTP2::SocketInput.new(buffer, count)) do |bytes|
        bytes.to_unsafe.should eq(buffer.to_unsafe)
        received.write(bytes)
      end
    end
    received.to_slice.should eq(payload)
    socket.write_byte(42_u8)
    socket.flush
  end
  first.should eq(42_u8)
end

private def check_orderly_close(server, cert)
  payload = "last TLS record".to_slice
  {true, false}.each do |report_eof|
    first = with_transport(server, cert, "h2", true, payload) do |socket, raw|
      transport = Kemal::HTTP2::Transport.new(socket)
      # Let the client close, then deliver DATA and close_notify together.
      socket.write_byte(42_u8)
      socket.flush
      encrypted = raw.gets_to_end.to_slice.dup
      input = Kemal::HTTP2::SocketInput.new(encrypted, encrypted.size)
      received = IO::Memory.new
      if report_eof
        transport.receive?(input) { |bytes| received.write(bytes) }.should be_false
      else
        expect_raises(IO::EOFError) do
          transport.receive(input) { |bytes| received.write(bytes) }
        end
      end
      received.to_slice.should eq(payload)
    end
    first.should eq(42_u8)
  end
end

private def check_buffers(server, cert, protocol, buffered)
  first = with_transport(server, cert, protocol, buffered) do |socket, raw, original|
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
  end
  first.should eq(42_u8)
end

# Drive both slots without relying on TCP record boundaries or wall time.
private class BurstReader
  @index = 0

  def read(buffer)
    sizes = {4096, 8192, 64, 1, 4096, 16_384, 42, 2}
    return 0 if @index == sizes.size
    size = sizes[@index]
    @index += 1
    buffer[0, size].fill(@index.to_u8)
    size
  end
end

private class ReadSession < Kemal::HTTP2::Session
  def check_handler_backlog
    @handlers.add(2)
    [1, 3].each do |id|
      stream = Kemal::HTTP2::Stream.new(id, @events)
      stream.start_dispatch
      @streams[id] = stream
    end
    take_handler_yield?.should be_false
    closed(1, LibKemalH2::NO_ERROR)
    closed(3, LibKemalH2::NO_ERROR)
    # Coalesce closures and leave slots with the handlers until exit.
    take_handler_yield?.should be_true
    take_handler_yield?.should be_false
    @handlers.get.should eq(2)

    # A refused stream cannot wake an application writer.
    @streams[5] = Kemal::HTTP2::Stream.new(5, @events)
    closed(5, LibKemalH2::REFUSED_STREAM)
    take_handler_yield?.should be_false
    @handlers.sub(2)

    # A handler that already exited needs no scheduling turn.
    stream = Kemal::HTTP2::Stream.new(7, @events)
    stream.start_dispatch
    @streams[7] = stream
    closed(7, LibKemalH2::NO_ERROR)
    take_handler_yield?.should be_false
  end

  def check_resize
    spawn read_socket(BurstReader.new, Time::Span.zero)
    {4096, 16_384, 16_384, 4096, 4096, 16_384, 16_384, 4096}.each_with_index do |capacity, i|
      select
      when event = @events.receive
        input = event.as(Kemal::HTTP2::SocketInput)
        input.buffer.size.should eq(capacity)
        input.buffer[0, input.size].should eq(Bytes.new(input.size, (i + 1).to_u8))
        @read_buffers.send(input.buffer)
      when timeout(2.seconds)
        fail "Lost a socket buffer during resize"
      end
    end
    select
    when event = @events.receive
      event.should be_a(Kemal::HTTP2::SocketEOF)
    when timeout(2.seconds)
      fail "Reader did not reach EOF"
    end
  ensure
    @read_buffers.close
    @events.close
  end

  def check_reuse(payload)
    spawn read_socket
    received = IO::Memory.new
    buffers = {4096 => Set(UInt64).new, 16_384 => Set(UInt64).new}
    capacity = 4096
    large_reads = 0
    while received.size < payload.size
      select
      when event = @events.receive
        input = event.as(Kemal::HTTP2::SocketInput)
        # TCP may fragment the initial records. Only a full read upgrades
        # the next buffer and enables a second slot.
        input.buffer.size.should eq(capacity)
        large_reads += 1 if capacity == 16_384
        capacity = 16_384 if input.size == capacity
        buffers[input.buffer.size] << input.buffer.to_unsafe.address
        receive_input(input) { |bytes| received.write(bytes) }.should be_true
      when timeout(3.seconds)
        fail "Reader did not recover a socket buffer"
      end
    end
    received.to_slice.should eq(payload)
    buffers[4096].size.should eq(1)
    buffers[16_384].size.should eq(Math.min(large_reads, 2))
  ensure
    @read_buffers.close
    @events.close
  end
end

private def check_socket_reuse(server, cert)
  payload = Bytes.new(131_073) { |i| (i % 251).to_u8 }
  first = with_transport(server, cert, "h2", true, payload) do |socket|
    listener = Kemal::HTTP2::Server.new(HTTP::ErrorHandler.new)
    ReadSession.new(listener, socket).check_reuse(payload)
    socket.write_byte(42_u8)
    socket.flush
  end
  first.should eq(42_u8)
end

private class DeadlineSession < Kemal::HTTP2::Session
  def check_schedule
    setup
    now = Kemal::HTTP2.now
    # A new header block could start immediately after this check.
    check_interval.should eq(30.seconds)
    @activity = now - 40.seconds
    expire(now).should eq(now + 20.seconds)

    # An open stream suspends idle expiry. Check the nearest active
    # deadline even when the other stream has just made progress.
    first = Kemal::HTTP2::Stream.new(1, @events)
    second = Kemal::HTTP2::Stream.new(3, @events)
    @streams[1] = first
    @streams[3] = second
    first.progress = now - 112.seconds
    second.progress = now
    @activity = now - 59.seconds
    expire(now).should eq(now + 8.seconds)
    @header_since = now - 27.seconds
    expire(now).should eq(now + 3.seconds)
    @header_since = nil
    first.progress = now
    expire(now).should eq(now + 30.seconds)
    second.progress = now - 119_500.milliseconds
    expire(now).should eq(now + 1.second)
  ensure
    LibKemalH2.free(@native) unless @native.null?
  end
end

private def check_session_deadlines(server, cert)
  with_transport(server, cert, "h2", true) do |socket|
    listener = Kemal::HTTP2::Server.new(HTTP::ErrorHandler.new)
    DeadlineSession.new(listener, socket).check_schedule
  end
end

private def check_session_teardown(server, cert)
  with_transport(server, cert, "h2", true) do |socket|
    listener = Kemal::HTTP2::Server.new(HTTP::ErrorHandler.new)
    session = Kemal::HTTP2::Session.new(listener, socket)
    events = session.@events
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.start_dispatch(receive_body: true)
    session.@streams[1] = stream
    # A handler may queue output after the reader has signalled EOF.
    events.send(Kemal::HTTP2::SocketEOF.new)
    events.send(Kemal::HTTP2::Output.new(1, Bytes.new(32_768), true))
    events.send(Kemal::HTTP2::Reset.new(1))
    session.run
    session.@read_buffers.closed?.should be_true
    events.closed?.should be_true
    expect_raises(Channel::ClosedError) { events.receive }
    stream.input.not_nil!.closed?.should be_true
    listener.stats.stream_closures[:disconnected].should eq(1)
  end
end

describe Kemal::HTTP2::Transport do
  it "preserves stricter timeouts, tunes TCP only for HTTP/2 and restores fallback buffering" do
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
        check_timeouts(server, cert.path)
        check_fragmented_input(server, cert.path)
        check_orderly_close(server, cert.path)
        check_socket_reuse(server, cert.path)
        with_transport(server, cert.path, "h2", true) do |socket|
          listener = Kemal::HTTP2::Server.new(HTTP::ErrorHandler.new)
          session = ReadSession.new(listener, socket)
          session.check_handler_backlog
          session.check_resize
          socket.write_byte(42_u8)
          socket.flush
        end
        check_session_deadlines(server, cert.path)
        check_session_teardown(server, cert.path)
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
