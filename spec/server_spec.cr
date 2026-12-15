require "spec"
require "digest/sha256"
require "../src/http2"
require "./support/interop_routes"

{% if !flag?(:without_mt) && compare_versions(Crystal::VERSION, "1.21.0") >= 0 %}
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

post "/early" do |env|
  env.response.status_code = 413
  "upload declined"
end

flushed_upload = Channel(String).new(1)
post "/upload-after-flush" do |env|
  env.response.status_code = env.params.query["status"].to_i
  env.response.content_length = 0
  env.response.flush
  if env.params.query["read"]?
    begin
      flushed_upload.send(env.request.body.not_nil!.gets_to_end)
    rescue IO::Error
      flushed_upload.send("cancelled")
    end
  end
  ""
end

get "/upload-after-flush" do
  flushed_upload.receive
end

completed_upload = Channel(IO).new(1)
post "/upload-eof" do |env|
  body = env.request.body.not_nil!
  data = body.gets_to_end
  completed_upload.send(body)
  data
end

get "/upload-eof" do
  completed_upload.receive.read_byte.nil? ? "eof" : "data"
rescue IO::Error
  "cancelled"
end

post "/json" do |env|
  env.params.json["name"].as(String)
end

post "/form" do |env|
  env.params.body["field"]
end

spooled = Channel(String).new(2)
before_post "/multipart" do |env|
  upload = env.params.files["file"]
  spooled.send(upload.path)
  if env.params.body["action"] == "decline"
    halt env, status_code: 422, response: "declined"
  end
end

post "/multipart" do |env|
  upload = env.params.files["file"]
  digest = upload.open { |file| Digest::SHA256.hexdigest(file) }
  "#{upload.filename} #{upload.size} #{digest}"
end

get "/failed-download" do |env|
  File.tempfile("kemal-download", ".txt") do |file|
    file << "partial download"
    file.flush
    send_file(env, file.path, filename: "report.txt")
    raise "failed before sending the file"
  ensure
    file.delete
  end
end

get "/asset" do |env|
  File.tempfile("kemal-asset", ".txt") do |file|
    file << ("0123456789abcdef" * 8192)
    file.flush
    send_file(env, file.path)
  ensure
    file.delete
  end
  ""
end

headers_ack = Channel(Nil).new(1)
get "/flush-headers" do |env|
  env.response.cookies["stage"] = HTTP::Cookie.new("stage", "started")
  env.response.flush
  select
  when headers_ack.receive
    "acknowledged"
  when timeout(1.second)
    "late"
  end
end

get "/ack-headers" do
  headers_ack.send(nil)
  "ok"
end

get "/flush-empty" do |env|
  env.response.flush
  ""
end

get "/fixed" do |env|
  env.response.content_length = 6
  env.response.print "abc"
  env.response.flush
  "def"
end

get "/late-length/:mode" do |env|
  response = env.response
  response.content_length = 6 if env.params.url["mode"] == "fixed"
  response.print "abc"
  response.flush
  # Middleware can still edit the map after the headers went on the wire.
  response.headers["Content-Length"] = "3"
  "def"
end

get "/partial" do |env|
  env.response.content_length = 6
  env.response.print "abc"
  env.response.flush
  raise "expected partial response"
end

get "/error" do |env|
  env.response.print "discard me"
  raise "expected test exception"
end

get "/buffered-error" do |env|
  env.response.headers["X-Request-Id"] = "kept"
  env.response.headers["Content-Encoding"] = "gzip"
  env.response.content_length = 128
  env.response.write(Bytes[0x1f, 0x8b, 0x08])
  raise "error before flush"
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

post "/size" do |env|
  env.params.raw_body.bytesize.to_s
end

cancelled = Channel(String).new(1)
post "/cancel-upload" do |env|
  env.response.print "ready"
  env.response.flush
  begin
    # Some clients send an empty DATA/END_STREAM before their reset.
    # Both EOF and a reset release the reader. No payload was submitted.
    cancelled.send("reader-eof") if env.request.body.not_nil!.read_byte.nil?
  rescue IO::Error
    cancelled.send("reader-reset")
  end
  ""
end

get "/cancel" do |env|
  begin
    block = "a" * 16_384
    256.times { env.response.print(block) }
    "unexpected completion"
  rescue IO::Error
    cancelled.send("writer")
    ""
  end
end

get "/cancelled" do
  select
  when result = cancelled.receive
    result
  when timeout(2.seconds)
    "still waiting"
  end
end

get "/cached" do |env|
  env.response.status_code = 304
  ""
end

get "/no-content" do |env|
  env.response.status_code = 204
  env.response.content_length = 0
  ""
end

get "/reset-content" do |env|
  env.response.status_code = 205
  "unused"
end

get "/cached-length" do |env|
  env.response.status_code = 304
  env.response.content_length = 42
  ""
end

get "/redirect" do |env|
  env.redirect "/"
end

get "/empty" do |env|
  env.response.status_code = 204
  ""
end

# Model application cleanup that continues after the response has ended.
# A separate HTTP/1.1 request releases the handlers, one at a time or all.
cleanup = Channel(Nil).new
sse "/cleanup" do |stream, env|
  stream.send("done")
  stream.close
  select
  when cleanup.receive?
  when timeout(5.seconds)
    raise "Timed out waiting for cleanup"
  end
end

post "/cleanup/one" do
  cleanup.send(nil)
  "released"
end

post "/cleanup/all" do
  cleanup.close
  "released"
end

post "/hold" do |env|
  env.response.print "ready"
  env.response.flush
  env.request.body.not_nil!.gets_to_end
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

forced = Channel(Nil).new(1)
get "/blocked-at-shutdown" do |env|
  begin
    env.response.print("x" * 32_768)
  rescue IO::Error
    forced.send(nil)
  end
  ""
end

fallback_stop = Channel(Nil).new
sse "/fallback-drain" do |stream, env|
  stream.send("ready")
  select
  when fallback_stop.receive?
    stream.send("finished")
  when timeout(5.seconds)
    raise "Shutdown was never triggered"
  end
end

sse "/drain" do |stream, env|
  stream.send("starting")
  Kemal.stop
  fallback_stop.close
  sleep 100.milliseconds
  stream.send("finished")
end

private class RetryMiddleware
  include HTTP::Handler

  def call(context : HTTP::Server::Context)
    call_next context
  end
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
        server = Kemal::HTTP2.enable(tls, max_streams: 16, max_handlers: 17,
          idle_timeout: 1.second, stream_timeout: 2.seconds, fallback_timeout: 1.second)
        server.max_connections.should eq(256)
        server.max_handlers.should eq(17)
        server.fallback_timeout.should eq(1.second)
        Kemal.config.handlers.count(late).should eq(1)
        server.max_headers_size = 1024
        address = server.bind_tls("127.0.0.1", 0, tls)
        expect_raises(ArgumentError) { Kemal::HTTP2.enable(tls) }

        result = Channel(Bool).new(1)
        Kemal.run(args: nil, trap_signal: false) do
          spawn do
            begin
              success = Process.run("node", [File.join(__DIR__, "client.mjs"), address.port.to_s, cert.path, {{ flag?(:without_zlib) }}.to_s], output: STDOUT, error: STDERR).success?
            ensure
              result.send(success || false)
              Kemal.stop if Kemal.config.running
            end
          end
        end
        server.closed?.should be_true
        server.active_sessions.should eq(0)
        server.active_connections.should eq(0)
        server.active_handlers.should eq(0)
        Kemal::InitHandler::INSTANCE.in_flight.should eq(0)
        result.receive.should be_true
        scenario = ENV["H2_SCENARIO"]?
        stats = server.stats
        stats.active_connections.should eq(0)
        stats.active_sessions.should eq(0)
        stats.active_handlers.should eq(0)
        stats.pending_handshakes.should eq(0)
        stats.completed_requests.should be > 0
        if !scenario || scenario == "admission"
          stats.refused_streams.should eq(2)
          stats.rejected_http1_requests.should eq(1)
          stats.stream_closures[:refused].should eq(2)
        end
        if !scenario || scenario == "timeouts"
          stats.idle_timeouts.should be >= 1
          stats.stream_timeouts.should be >= 1
          stats.stream_closures[:cancelled].should be >= 1
        end
        if !scenario || scenario == "headers"
          stats.stream_closures[:protocol_error].should eq(1)
          stats.stream_closures[:no_error].should be > 0
          stats.stream_closures.clear
          server.stats.stream_closures[:protocol_error].should eq(1)
        end
        if !scenario || scenario == "multipart"
          2.times do
            select
            when path = spooled.receive
              File.exists?(path).should be_false
            else
              fail "Expected multipart uploads to reach the before filter"
            end
          end
        end
        if !scenario || scenario == "shutdown"
          select
          when forced.receive
          when timeout(1.second)
            fail "Shutdown did not release the blocked writer"
          end
        end
      ensure
        key.delete
      end
    ensure
      cert.delete
    end
  end
end
