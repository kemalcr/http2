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

get "/large" do
  "x" * 100_000
end

get "/cached" do |env|
  env.response.status_code = 304
  ""
end

get "/redirect" do |env|
  env.redirect "/"
end

get "/empty" do |env|
  env.response.status_code = 204
  ""
end
