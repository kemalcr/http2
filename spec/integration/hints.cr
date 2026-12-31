require "../support/interop_routes"

get "/hint-fields" do |env|
  # Including :status, exercise both sides of the native field buffer.
  {7, 8, 9, 32, 2}.each do |count|
    fields = HTTP::Headers.new
    (count - 1).times { |i| fields["X-Hint-#{i}"] = "#{count}-#{i}" }
    Kemal::HTTP2.early_hints(env, fields)
  end
  12.times { |i| env.response.headers.add("Set-Cookie", "id#{i}=#{i}") }
  "done"
end
