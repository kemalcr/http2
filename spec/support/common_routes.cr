get "/" do |env|
  env.request.version
end

get "/hello/:name" do |env|
  env.response.headers.add("Set-Cookie", "one=1")
  env.response.headers.add("Set-Cookie", "two=2")
  "#{env.params.url["name"]} #{env.params.query["q"]} #{env.request.headers["Host"]}"
end

post "/echo" do |env|
  env.request.body.try &.gets_to_end
end

get "/error" do |env|
  env.response.print "discard me"
  raise "expected test exception"
end
