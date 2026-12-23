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
