# Model application cleanup that continues after the response has ended.
# A separate HTTP/1.1 request releases the handlers, one at a time or all.
cleanup = Channel(Nil).new
sse "/cleanup" do |stream, env|
  stream.send("done")
  stream.close
  select
  when cleanup.receive?
  when timeout(5.seconds)
    raise "Timed out waiting for cleanup"
  end
end

post "/cleanup/one" do
  cleanup.send(nil)
  "released"
end

post "/cleanup/all" do
  cleanup.close
  "released"
end

post "/hold" do |env|
  env.response.print "ready"
  env.response.flush
  env.request.body.not_nil!.gets_to_end
end

Integration.after_scenario("admission") do |server|
  stats = server.stats
  stats.refused_streams.should eq(2)
  stats.rejected_http1_requests.should eq(1)
  stats.stream_closures[:refused].should eq(2)
end
