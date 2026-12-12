require "../src/kemal-http2"

{% if !flag?(:without_mt) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(ENV.fetch("WORKERS", "1").to_i)
{% end %}

Kemal.config.logging = false
Kemal.config.serve_static = false
get "/work/:id" do |env|
  sleep 2.milliseconds
  "result-#{env.params.url["id"]}"
end

post "/copy" do |env|
  env.response.content_type = "application/octet-stream"
  IO.copy(env.request.body.not_nil!, env.response)
  ""
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls)
Kemal.run
