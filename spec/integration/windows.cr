window_release = Channel(Nil).new(1)
get "/window" do |env|
  env.response.flush
  env.response.print "x" * env.params.query["size"].to_i
  env.response.flush
  if env.params.query["hold"]?
    select
    when window_release.receive
    when timeout(3.seconds)
      raise "Client did not shrink the window"
    end
  end
  ""
end

get "/window/release" do |env|
  window_release.send(nil)
  env.response.status_code = 204
  ""
end
