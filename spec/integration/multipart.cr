require "digest/sha256"

spooled = Channel(String).new(5)
inspect_spool = Channel(Nil).new(1)
spool_digest = Channel(String).new(1)
before_post "/multipart" do |env|
  upload = env.params.files["file"]
  spooled.send(upload.path)
  case env.params.body["action"]
  when "decline"
    halt env, status_code: 422, response: "declined"
  when "error"
    raise "filter failed after parsing the upload"
  end
end

post "/multipart" do |env|
  upload = env.params.files["file"]
  action = env.params.body["action"]
  case action
  when "finish"
    env.response.print "ready"
    env.response.close
    # The client releases us only after receiving END_STREAM.
    select
    when inspect_spool.receive
    when timeout(3.seconds)
      raise "Missing spool inspection request"
    end
  when "cancel"
    begin
      env.response.print "x" * 32_768
      env.response.flush
      raise "Expected the client to cancel the download"
    rescue IO::Error
      # The response ended while this handler still owns the upload.
    end
  end
  digest = upload.open { |file| Digest::SHA256.hexdigest(file) }
  if action == "accept"
    "#{upload.filename} #{upload.size} #{digest}"
  else
    spool_digest.send(digest)
    ""
  end
end

get "/multipart/verify" do |env|
  inspect_spool.send(nil) if env.params.query["release"]?
  select
  when digest = spool_digest.receive
    digest
  when timeout(3.seconds)
    "missing digest"
  end
end

Integration.after_scenario("multipart") do
  5.times do
    select
    when path = spooled.receive
      File.exists?(path).should be_false
    else
      fail "Expected multipart uploads to reach the before filter"
    end
  end
end
