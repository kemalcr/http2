cancelled = Channel(String).new(1)
post "/cancel-upload" do |env|
  env.response.print "ready"
  env.response.flush
  begin
    # Some clients send an empty DATA/END_STREAM before their reset.
    # Both EOF and a reset release the reader. No payload was submitted.
    cancelled.send("reader-eof") if env.request.body.not_nil!.read_byte.nil?
  rescue IO::Error
    cancelled.send("reader-reset")
  end
  ""
end

get "/cancel" do |env|
  begin
    block = "a" * 16_384
    256.times { env.response.print(block) }
    "unexpected completion"
  rescue IO::Error
    cancelled.send("writer")
    ""
  end
end

get "/cancelled" do
  select
  when result = cancelled.receive
    result
  when timeout(2.seconds)
    "still waiting"
  end
end
