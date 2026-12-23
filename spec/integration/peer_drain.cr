post "/peer-drain" do |env|
  # Let the client start its graceful shutdown while this request is live.
  env.response.flush
  env.request.body.not_nil!.gets_to_end
end
