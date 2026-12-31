require "../src/http2"

{% if !flag?(:without_mt) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(ENV.fetch("WORKERS", "1").to_i)
{% end %}

Kemal.config.logging = false
Kemal.config.serve_static = false
delay = ENV.fetch("DELAY_MS", "2").to_i.milliseconds
get "/work/:id" do |env|
  sleep delay if delay > Time::Span.zero
  "result-#{env.params.url["id"]}"
end

# A fixed payload isolates response buffering from upload and generation costs.
download = Bytes.new(ENV.fetch("RESPONSE_BYTES", "0").to_i) { |i| (i % 251).to_u8 }
get "/download" do |env|
  env.response.content_type = "application/octet-stream"
  env.response.write(download)
  ""
end

# Consume a streaming upload without sending the entire payload back.
post "/upload" do |env|
  body = env.request.body.not_nil!
  buffer = uninitialized UInt8[16_384]
  count = 0_i64
  while (n = body.read(buffer.to_slice)) > 0
    count += n
  end
  count.to_s
end

post "/copy" do |env|
  env.response.content_type = "application/octet-stream"
  IO.copy(env.request.body.not_nil!, env.response)
  ""
end

# Only the disposable benchmark server exposes process-wide counters.
get "/metrics" do
  cpu = Process.times
  {cpuSeconds: cpu.utime + cpu.stime, allocatedBytes: GC.stats.total_bytes}.to_json
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
# Resource snapshots use one extra HTTP/1.1 connection alongside both pools.
limit = ENV["RESOURCES"]? == "1" ? 1025 : 1024
Kemal::HTTP2.enable(tls, max_connections: limit, max_handlers: limit,
  max_client_connections: nil, max_client_handlers: nil)
Kemal.run
