require "../support/cancellation_routes"

Integration.after_scenario("timeouts") do |server|
  stats = server.stats
  stats.idle_timeouts.should be >= 1
  stats.stream_timeouts.should be >= 1
  stats.stream_closures[:cancelled].should be >= 1
end
