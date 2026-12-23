require "digest/sha256"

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
