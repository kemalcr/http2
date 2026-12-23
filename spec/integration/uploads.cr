require "../support/interop_routes"

post "/early" do |env|
  env.response.status_code = 413
  "upload declined"
end

post "/read-one" do |env|
  body = env.request.body.not_nil!
  first = body.read_byte
  body.close
  "#{first} #{body.closed?}"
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

post "/size" do |env|
  env.params.raw_body.bytesize.to_s
end
