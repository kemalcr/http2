require "spec"
require "../src/kemal-http2"

{% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(4) if ENV["SPEC_PARALLEL"]?
{% end %}

get "/" do |env|
  env.request.version
end

get "/hello/:name" do |env|
  env.response.headers.add("Set-Cookie", "one=1")
  env.response.headers.add("Set-Cookie", "two=2")
  "#{env.params.url["name"]} #{env.params.query["q"]} #{env.request.headers["Host"]}"
end

post "/echo" do |env|
  env.request.body.try &.gets_to_end
end

get "/error" do |env|
  env.response.print "discard me"
  raise "expected test exception"
end

get "/headers" do |env|
  env.response.headers["Connection"] = "X-Local, keep-alive"
  env.response.headers["X-Local"] = "drop"
  env.response.headers["Keep-Alive"] = "timeout=5"
  env.response.headers["X-Public"] = "keep"
  env.response.cookies["session"] = HTTP::Cookie.new("session", "hello")
  "ok"
end

get "/large" do
  "x" * 100_000
end

get "/empty" do |env|
  env.response.status_code = 204
  ""
end

resume = Channel(Nil).new(1)

get "/resume" do
  resume.send(nil)
  "ok"
end

sse "/events" do |stream, env|
  stream.send("first")
  # The second event requires another request on this very connection.
  select
  when resume.receive
  when timeout(5.seconds)
    raise "The client did not receive the first event in time"
  end
  stream.send("second")
end

describe Kemal::HTTP2 do
  it "serves both protocols on one TLS listener and stops cleanly" do
    File.tempfile("kemal-cert") do |cert|
      File.tempfile("kemal-key") do |key|
        args = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=localhost", "-keyout", key.path, "-out", cert.path]
        Process.run("openssl", args).success?.should be_true
        tls = OpenSSL::SSL::Context::Server.new
        tls.certificate_chain = cert.path
        tls.private_key = key.path
        Kemal.config.env = "production"
        Kemal.config.logging = false
        server = Kemal::HTTP2.enable(tls)
        address = server.bind_tls("127.0.0.1", 0, tls)
        expect_raises(ArgumentError) { Kemal::HTTP2.enable(tls) }

        result = Channel(Bool).new(1)
        Kemal.run(args: nil, trap_signal: false) do
          spawn do
            begin
              success = Process.run("node", [File.join(__DIR__, "client.mjs"), address.port.to_s, cert.path], output: STDOUT, error: STDERR).success?
            ensure
              result.send(success || false)
              Kemal.stop
            end
          end
        end
        server.closed?.should be_true
        result.receive.should be_true
      end
    end
  end
end
