Integration.after_scenario("faults") do |server|
  server.stats.fault_limits.should eq(2)
end
