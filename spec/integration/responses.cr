require "digest/sha256"

get "/grow-response/:size" do |env|
  size = env.params.url["size"].to_i
  env.response.print "a" * 1023
  env.response.output.write_byte(98_u8)
  # Exercise both growth steps before a large final write.
  if size >= 1026
    env.response.print "cc"
    env.response.print "c" * (size - 1026)
  else
    env.response.print "c" * (size - 1024)
  end
  env.response.headers["X-Buffered"] = "yes" unless env.response.headers_sent?
  ""
end

get "/output-mode/:mode" do |env|
  response = env.response
  response.reset # Exercise the body directly even with compression enabled.
  output = response.output.as(HTTP::Server::Response::Output)
  output.buffer_size = 4096
  output << "prefix"
  case env.params.url["mode"]
  when "sync"
    output.sync = true
    output.write_byte(33_u8)
  when "line"
    output.flush_on_newline = true
    # The part after the newline fits the configured buffer.
    output << "x" * 3000 + "\n" + "y" * 2000
  when "direct"
    output << "z" * 4096
  else
    output << "b" * 4090
    raise "Premature flush" if response.headers_sent?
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

get "/replace-large/:mode" do |env|
  response = env.response
  response.headers["X-Draft"] = "old"
  response.print "draft"
  response.reset
  mode = env.params.url["mode"]
  response.print(mode == "large" ? "π" * 16_384 : "π")
  response.flush if mode == "flush"
  "tail"
end

get "/fixed" do |env|
  env.response.content_length = 6
  env.response.print "abc"
  env.response.flush
  "def"
end

get "/declared/:mode" do |env|
  case env.params.url["mode"]
  when "direct"
    env.response.content_length = 0
    "x" * 32_768
  when "buffered"
    env.response.content_length = 4
    "abc"
  when "conflict"
    env.response.headers["Content-Length"] = ["3", "4"]
    "abc"
  else
    env.response.headers["Content-Length"] = ["3", "3"]
    "abc"
  end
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

get "/partial-close/:mode" do |env|
  response = env.response
  mode = env.params.url["mode"]
  response.content_length = 6
  response.print "abc"
  response.flush
  case mode
  when "short" then response.print "d"
  when "long"  then response.print "defg"
  when "exact" then response.print "def"
  end
  response.close
  ""
end

# A file can shrink between reading its size and copying the last chunk.
get "/short-file" do |env|
  File.tempfile("kemal-short") do |file|
    file << "x" * 32_768
    file.flush
    env.response.content_length = file.size
    file.truncate(16_384)
    file.rewind
    IO.copy(file, env.response)
    env.response.flush
  ensure
    file.delete
  end
  ""
end

after_get "/short-file" do |env|
  env.response.close
end

get "/buffered-error" do |env|
  env.response.headers["X-Request-Id"] = "kept"
  env.response.headers["Content-MD5"] = "old"
  env.response.headers["Digest"] = "sha-256=old"
  env.response.headers["ETag"] = %("draft")
  env.response.headers["Last-Modified"] = "Wed, 21 Oct 2015 07:28:00 GMT"
  env.response.headers["Content-Encoding"] = "gzip"
  env.response.content_length = 128
  env.response.write(Bytes[0x1f, 0x8b, 0x08])
  raise "error before flush"
end

get "/replace-body" do |env|
  response = env.response
  response.headers["ETag"] = %("draft")
  digest_type = env.params.query["digest"]?
  if digest_type
    digest = "sha-256=:#{Base64.strict_encode(Digest::SHA256.digest("draft-"))}:"
    response.headers["Content-Digest"] = digest
    response.headers["Repr-Digest"] = digest
  end
  response.headers["Last-Modified"] = "Wed, 21 Oct 2015 07:28:00 GMT"
  response.print "draft-"
  response.headers["X-Draft-Encoding"] = response.headers["Content-Encoding"]? || "identity"
  raise "could not discard draft" unless response.discard_unsent_body
  if digest_type
    name = digest_type == "content" ? "Content-Digest" : "Repr-Digest"
    response.headers[name] = "sha-256=:#{Base64.strict_encode(Digest::SHA256.digest("final"))}:"
  end
  "final"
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
