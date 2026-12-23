get "/large" do
  "x" * 100_000
end

get "/addresses" do |env|
  {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
    "#{env.request.remote_address} #{env.request.local_address}"
  {% else %}
    "#{env.remote_address} #{env.local_address}"
  {% end %}
end

post "/body-state" do |env|
  request = env.request
  body = request.body
  state = body ? (body.read_byte || "eof") : "absent"
  "#{request.content_length || "unknown"} #{state}"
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
