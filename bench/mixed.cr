require "../src/kemal-http2"

{% if !flag?(:without_mt) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(ENV.fetch("WORKERS", "1").to_i)
{% end %}

Kemal.config.logging = false
Kemal.config.serve_static = false

# Only the disposable loopback fixture exposes these synchronization points.
release = Atomic(Channel(Nil)).new(Channel(Nil).new)
sse "/events/:id" do |stream, env|
  id = env.params.url["id"]
  gate = release.get
  stream.send("start-#{id}")
  select
  when gate.receive?
    stream.send("end-#{id}")
  when timeout(90.seconds)
    raise "Timed out waiting for the benchmark client"
  end
end

post "/release" do
  release.swap(Channel(Nil).new).close
  "released"
end

post "/upload" do |env|
  input = env.request.body.not_nil!
  env.response.print "ready-"
  env.response.flush
  input.gets_to_end
end

get "/check/:id" do |env|
  "ok-#{env.params.url["id"]}"
end

post "/collect" do |env|
  server = Kemal.config.server.as(Kemal::HTTP2::Server).stats
  GC.collect
  gc = GC.stats
  # Exclude this HTTP/1.1 control request.
  {
    connections:   server.active_connections - 1,
    sessions:      server.active_sessions,
    handshakes:    server.pending_handshakes,
    handlers:      Kemal::InitHandler::INSTANCE.in_flight - 1,
    admitted:      server.active_handlers - 1,
    closedStreams: server.stream_closures.values.sum,
    heapUsedKiB:   (gc.heap_size - gc.free_bytes) // 1024,
    heapSizeKiB:   gc.heap_size // 1024,
    heapFreeKiB:   gc.free_bytes // 1024,
    unmappedKiB:   gc.unmapped_bytes // 1024,
    allocatedKiB:  gc.total_bytes // 1024,
  }.to_json
end

File.tempfile("kemal-mixed", ".bin") do |file|
  block = Bytes.new(65_536) { |i| (i % 251).to_u8 }
  128.times { file.write(block) }
  file.flush
  get "/file" do |env|
    send_file(env, file.path)
    ""
  end

  tls = OpenSSL::SSL::Context::Server.new
  tls.certificate_chain = ENV["TLS_CERT"]
  tls.private_key = ENV["TLS_KEY"]
  Kemal::HTTP2.enable(tls, max_connections: 1024, max_handlers: 2048, fallback_timeout: 10.seconds)
  Kemal.run
ensure
  file.delete
end
