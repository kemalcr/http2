require "../../src/kemal-http2"

post "/copy" do |env|
  env.response.content_type = "application/octet-stream"
  IO.copy(env.request.body.not_nil!, env.response)
  ""
end

get "/hints" do |env|
  env.response.headers["X-Final"] = "  blue  sky\t"
  %w[one two].each do |asset|
    Kemal::HTTP2.early_hints(env, HTTP::Headers{
      "Link"           => " \t</#{asset}.css>; rel=preload  ",
      "Content-Length" => "123",
      "Connection"     => "X-Local",
      "X-Local"        => "omit",
    })
  end
  env.response.status_code = 201
  "ready"
end

get "/invalid-final/:code" do |env|
  env.response.status_code = env.params.url["code"].to_i
  env.response.headers["X-Discard"] = "uncommitted"
  "should not be sent"
end
