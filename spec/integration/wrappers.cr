get "/wrapped/:mode" do |env|
  response = env.response
  mode = env.params.url["mode"]
  copy = IO::Memory.new
  response.output = IO::MultiWriter.new(response.output, copy, sync_close: mode == "forward")
  if mode == "reset"
    response.print "draft"
    response.reset
  elsif mode.in?("forward", "discard")
    response.print "draft"
    raise "could not discard draft" unless response.discard_unsent_body
  end
  response.print "final"
  response.headers["X-Observed"] = copy.to_s
  response.headers["ETag"] = %("v2")
  if mode == "flush"
    response.flush
    response.print "-tail"
  end
  response.close if mode == "explicit"
  ""
end
