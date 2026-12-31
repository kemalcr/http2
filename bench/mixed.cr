require "../src/http2"
require "weak_ref"

# Only the benchmark can inspect the listener's session set. Keep a bounded
# sample from the first full round without keeping those sessions alive.
class Kemal::HTTP2::Server
  @first_batch : Array(WeakRef(Kemal::HTTP2::Session))?

  def first_batch_alive : Int32?
    @guard.synchronize do
      if @first_batch.nil? && @sessions.size == 1000
        @first_batch = @sessions.map { |session| WeakRef.new(session) }
      end
      @first_batch.try &.count { |ref| !ref.value.nil? }
    end
  end
end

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

track_sessions = ENV["TRACK_SESSIONS"]? == "1"
force_gc = ENV["FORCE_GC"]? != "0"
post "/collect" do |env|
  listener = Kemal.config.server.as(Kemal::HTTP2::Server)
  server = listener.stats
  # A final collection can follow a complete run with automatic GC.
  collect = force_gc || env.request.query == "gc=1"
  GC.collect if collect
  cpu = Process.times
  gc = GC.stats
  # Exclude this HTTP/1.1 control request.
  snapshot = {
    cpuSeconds:    cpu.utime + cpu.stime,
    collections:   GC.prof_stats.gc_no,
    forcedGC:      collect,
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
  }
  if track_sessions
    snapshot.merge(firstBatchAlive: listener.first_batch_alive).to_json
  else
    snapshot.to_json
  end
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
  Kemal::HTTP2.enable(tls, max_connections: 1024, max_handlers: 2048, fallback_timeout: 10.seconds,
    max_client_connections: nil, max_client_handlers: nil)
  Kemal.run
ensure
  file.delete
end
