require "../../src/kemal-http2"

# Consume the entire request before responding so that uploads and trailers
# are processed before the application closes its side of the stream.
private def receive_request(env)
  env.request.body.try &.skip_to_end
  "Hello from Kemal over #{env.request.version}"
end

get "/" do |env|
  receive_request(env)
end

post "/" do |env|
  receive_request(env)
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls)
Kemal.run
