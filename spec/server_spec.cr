require "spec"
require "../src/http2"
require "./support/common_routes"

{% if !flag?(:without_mt) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
  Fiber::ExecutionContext.default.resize(4) if ENV["SPEC_PARALLEL"]?
{% end %}

# A full run shares one listener. Each scenario owns its routes and any
# checks that need the final server state after shutdown.
module Integration
  private CHECKS = [] of Proc(Kemal::HTTP2::Server, Nil)

  def self.after_scenario(name : String, &check : Kemal::HTTP2::Server -> Nil)
    selected = ENV["H2_SCENARIO"]?
    CHECKS << check if !selected || selected == name
  end

  def self.verify(server)
    CHECKS.each(&.call(server))
  end
end

# The parallel runner compiles a set of fixtures once, then picks one
# scenario per process. A client can also use only the common routes.
{% if names = env("H2_SCENARIO") %}
  {% for name in names.split(",") %}
    {% if name =~ /^[a-zA-Z0-9_-]+$/ && file_exists?(__DIR__ + "/integration/" + name + ".cr") %}
      require {{ "./integration/" + name }}
    {% end %}
  {% end %}
{% else %}
  require "./integration/*"
{% end %}

private class RetryMiddleware
  include HTTP::Handler

  def call(context : HTTP::Server::Context)
    call_next context
  end
end

private def with_test_tls(&)
  File.tempfile("kemal-cert") do |cert|
    File.tempfile("kemal-key") do |key|
      args = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
              "-subj", "/CN=localhost", "-keyout", key.path, "-out", cert.path]
      Process.run("openssl", args).success?.should be_true
      tls = OpenSSL::SSL::Context::Server.new
      tls.certificate_chain = cert.path
      tls.private_key = key.path
      yield tls, cert.path
    ensure
      key.delete
    end
  ensure
    cert.delete
  end
end

private def enable_test_server(tls)
  Kemal.config.env = "production"
  Kemal.config.logging = false
  Kemal.config.shutdown_timeout = 500.milliseconds
  Kemal.config.max_request_body_size = 1_048_576
  gzip true if ENV["SPEC_GZIP"]?

  # An invalid option must not freeze the middleware chain on retry.
  before = Kemal.config.handlers.dup
  previous_tls = Kemal.config.ssl
  expect_raises(ArgumentError, "max_handlers must be positive") do
    Kemal::HTTP2.enable(tls, max_handlers: 0)
  end
  Kemal.config.server.should be_nil
  Kemal.config.ssl.should eq(previous_tls)
  Kemal.config.handlers.size.should eq(before.size)
  Kemal.config.handlers.should eq(before)
  late = RetryMiddleware.new
  Kemal.config.add_handler(late)

  server = Kemal::HTTP2.enable(tls, max_streams: 16, max_handlers: 17, max_client_handlers: nil,
    idle_timeout: 1.second, stream_timeout: 2.seconds, fallback_timeout: 1.second)
  server.max_connections.should eq(256)
  server.max_handlers.should eq(17)
  server.fallback_timeout.should eq(1.second)
  Kemal.config.handlers.count(late).should eq(1)
  server.max_headers_size = 1024
  server.max_request_line_size = 512
  server
end

private def run_client(port, cert_path)
  args = [File.join(__DIR__, "client.mjs"), port.to_s, cert_path, {{ flag?(:without_zlib) }}.to_s]
  result = Channel(Bool).new(1)
  Kemal.run(args: nil, trap_signal: false) do
    spawn do
      begin
        success = Process.run("node", args, output: STDOUT, error: STDERR).success?
      ensure
        result.send(success || false)
        Kemal.stop if Kemal.config.running
      end
    end
  end
  result.receive.should be_true
end

describe Kemal::HTTP2 do
  it "serves both protocols on one TLS listener and stops cleanly" do
    with_test_tls do |tls, cert_path|
      server = enable_test_server(tls)
      address = server.bind_tls("127.0.0.1", 0, tls)
      expect_raises(ArgumentError) { Kemal::HTTP2.enable(tls) }
      run_client(address.port, cert_path)

      server.closed?.should be_true
      server.active_sessions.should eq(0)
      server.active_connections.should eq(0)
      server.active_handlers.should eq(0)
      Kemal::InitHandler::INSTANCE.in_flight.should eq(0)

      stats = server.stats
      stats.active_connections.should eq(0)
      stats.active_sessions.should eq(0)
      stats.active_handlers.should eq(0)
      stats.pending_handshakes.should eq(0)
      stats.completed_requests.should be > 0
      Integration.verify(server)
    end
  end
end
