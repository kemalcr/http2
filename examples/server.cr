require "../src/kemal-http2"

get "/" do |env|
  "Hello from Kemal over #{env.request.version}"
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls, max_connections: 256, max_handlers: 128, fallback_timeout: 60.seconds)
Kemal.run
