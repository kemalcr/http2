get "/headers" do |env|
  env.response.headers["Connection"] = "X-Local, keep-alive"
  env.response.headers["X-Local"] = "drop"
  env.response.headers["Keep-Alive"] = "timeout=5"
  env.response.headers["X-Public"] = "keep"
  env.response.cookies["session"] = HTTP::Cookie.new("session", "hello")
  "ok"
end

Integration.after_scenario("headers") do |server|
  stats = server.stats
  stats.stream_closures[:protocol_error].should eq(1)
  stats.stream_closures[:no_error].should be > 0
  stats.stream_closures.clear
  server.stats.stream_closures[:protocol_error].should eq(1)
end
