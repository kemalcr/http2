require "digest/sha256"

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

Integration.after_scenario("multipart") do
  2.times do
    select
    when path = spooled.receive
      File.exists?(path).should be_false
    else
      fail "Expected multipart uploads to reach the before filter"
    end
  end
end
