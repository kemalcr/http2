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
