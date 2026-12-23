resume = Channel(Nil).new(1)

get "/resume" do
  resume.send(nil)
  "ok"
end

sse "/events" do |stream, env|
  stream.comment("ready")
  stream.send("first\nπ")
  # The second event requires another request on this very connection.
  select
  when resume.receive
  when timeout(5.seconds)
    raise "The client did not receive the first event in time"
  end
  stream.send("second")
end
