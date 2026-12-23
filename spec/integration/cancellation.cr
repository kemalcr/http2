require "../support/cancellation_routes"

Integration.after_scenario("cancellation") do |server|
  server.stats.stream_closures[:disconnected].should be >= 2
end
