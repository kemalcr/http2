get "/headers" do |env|
  env.response.headers["Connection"] = "X-Local, keep-alive"
  env.response.headers["X-Local"] = "drop"
  env.response.headers["Keep-Alive"] = "timeout=5"
  env.response.headers["X-Public"] = "keep"
  env.response.cookies["session"] = HTTP::Cookie.new("session", "hello")
  env.response.headers["Date"] = "Wed, 21 Oct 2015 07:28:00 GMT"
  "ok"
end

get "/direct-status" do |env|
  env.response.respond_with_status(201)
  ""
end

Integration.after_scenario("headers") do |server|
  stats = server.stats
  # Both mismatched authorities and the unsupported scheme always fail.
  # The native library may also reject the initial over-budget header
  # block, and other scenarios provoke the same error in a full run.
  errors = stats.stream_closures[:protocol_error]
  errors.should be >= 3
  stats.stream_closures[:cancelled].should be >= 1
  stats.stream_closures[:no_error].should be > 0
  stats.stream_closures.clear
  server.stats.stream_closures[:protocol_error].should eq(errors)
end
