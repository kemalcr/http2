post "/json" do |env|
  env.params.json["name"].as(String)
end

post "/form" do |env|
  env.params.body["field"]
end
