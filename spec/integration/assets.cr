get "/failed-download" do |env|
  File.tempfile("kemal-download", ".txt") do |file|
    file << "partial download"
    file.flush
    env.response.headers["Content-Location"] = "/reports/old.txt"
    send_file(env, file.path, filename: "report.txt")
    raise "failed before sending the file"
  ensure
    file.delete
  end
end

get "/asset" do |env|
  File.tempfile("kemal-asset", ".txt") do |file|
    file << (env.params.query["small"]? ? "a" * 100 : "0123456789abcdef" * 8192)
    file.flush
    send_file(env, file.path)
  ensure
    file.delete
  end
  ""
end

get "/dynamic" do |env|
  env.response.headers["ETag"] = %("page-v1")
  env.response.headers["Vary"] = "Origin"
  env.response.flush if env.params.query["flush"]?
  "Hello World!" * 500
end

get "/late-fields" do |env|
  response = env.response
  response.headers["ETag"] = %("initial")
  response.print "buffered"
  # Middleware can still replace fields while the body is buffered.
  response.headers["ETag"] = %( W/"final"\t)
  response.headers["Vary"] = env.params.query["vary"]? || "Origin"
  response.headers.delete("Content-Encoding")
  response.flush if env.params.query["flush"]?
  ""
end

get "/encoded-length/:mode" do |env|
  response = env.response
  mode = env.params.url["mode"]
  body = "π" * 100
  tail = mode == "stream" ? (0...20_000).join(",") : ""
  response.print body
  # Middleware measures the original bytes while the encoder is active.
  response.content_length = body.bytesize + tail.bytesize
  response.flush if mode == "flush"
  tail
end
