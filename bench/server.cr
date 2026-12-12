require "../src/kemal-http2"

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(ENV.fetch("WORKERS", "1").to_i)
{% end %}

Kemal.config.logging = false
Kemal.config.serve_static = false
get "/work/:id" do |env|
  sleep 2.milliseconds
  "result-#{env.params.url["id"]}"
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls)
Kemal.run
