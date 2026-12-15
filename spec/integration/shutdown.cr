forced = Channel(Nil).new(1)
get "/blocked-at-shutdown" do |env|
  begin
    env.response.print("x" * 32_768)
  rescue IO::Error
    forced.send(nil)
  end
  ""
end

fallback_stop = Channel(Nil).new
sse "/fallback-drain" do |stream, env|
  stream.send("ready")
  select
  when fallback_stop.receive?
    stream.send("finished")
  when timeout(5.seconds)
    raise "Shutdown was never triggered"
  end
end

sse "/drain" do |stream, env|
  stream.send("starting")
  Kemal.stop
  fallback_stop.close
  sleep 100.milliseconds
  stream.send("finished")
end

Integration.after_scenario("shutdown") do
  select
  when forced.receive
  when timeout(1.second)
    fail "Shutdown did not release the blocked writer"
  end
end
