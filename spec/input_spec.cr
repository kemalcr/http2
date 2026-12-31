require "spec"
require "../src/http2"

describe Kemal::HTTP2::Input do
  it "keeps a short prefix small and grows a wrapped prefix in order" do
    events = Channel(Kemal::HTTP2::Event).new
    input = Kemal::HTTP2::Input.new(1, events)
    data = Bytes.new(500) { |i| (i % 251).to_u8 }
    input.push(Bytes.empty)
    input.@buffer.should be_empty
    input.push(data[0, 256])
    input.@buffer.size.should eq(256)
    input.read_fully(Bytes.new(200))
    input.push(data[256, 200])
    input.@buffer.size.should eq(256)
    input.push(data + 456)
    input.@buffer.size.should eq(4096)
    input.finish
    input.gets_to_end.to_slice.should eq(data + 200)
    input.@buffer.should be_empty
  end

  it "chooses the initial ring size from the first nonempty chunk" do
    events = Channel(Kemal::HTTP2::Event).new
    { {1, 256}, {257, 4096}, {4096, 4096}, {4097, 8192}, {16_384, 16_384} }.each do |size, capacity|
      input = Kemal::HTTP2::Input.new(1, events)
      input.push(Bytes.new(size))
      input.@buffer.size.should eq(capacity)
      input.close
      input.@buffer.should be_empty
    end
  end

  it "reuses a cleared ring only after the last byte is read" do
    pool = Kemal::HTTP2::Input::Pool.new
    events = Channel(Kemal::HTTP2::Event).new
    input = Kemal::HTTP2::Input.new(1, events, pool)
    data = Bytes.new(16_384, 42_u8)
    input.push(data)
    address = input.@buffer.to_unsafe.address
    input.finish
    input.read_byte.should eq(42)
    pool.take(data.size).should be_nil
    input.gets_to_end.to_slice.should eq(data + 1)

    other = Kemal::HTTP2::Input.new(3, events, pool)
    other.push(data[0, 9000])
    other.@buffer.to_unsafe.address.should eq(address)
    (other.@buffer + 9000).all?(&.zero?).should be_true
    input.read_byte.should be_nil
    input.close
    pool.take(data.size).should be_nil
    other.close
    other.close
    pool.take(data.size).not_nil!.all?(&.zero?).should be_true
    pool.take(data.size).should be_nil
  end

  it "copies a wrapped ring before returning it to the pool" do
    pool = Kemal::HTTP2::Input::Pool.new
    input = Kemal::HTTP2::Input.new(1, Channel(Kemal::HTTP2::Event).new, pool)
    data = Bytes.new(30_000) { |i| (i % 251).to_u8 }
    input.push(data[0, 16_000])
    input.read_fully(Bytes.new(10_000))
    input.push(data[16_000, 9000])
    input.push(data + 25_000)
    pool.take(16_384).not_nil!.all?(&.zero?).should be_true
    input.finish
    input.gets_to_end.to_slice.should eq(data + 10_000)
    pool.take(32_768).not_nil!.all?(&.zero?).should be_true
  end

  it "keeps shared slices out of the pool after a shallow copy" do
    pool = Kemal::HTTP2::Input::Pool.new
    input = Kemal::HTTP2::Input.new(1, Channel(Kemal::HTTP2::Event).new, pool)
    input.push(Bytes.new(16_384, 42_u8))
    input.finish
    copy = input.dup
    input.close
    pool.take(16_384).should be_nil
    copy.read_byte.should eq(42)
    copy.close
    pool.take(16_384).should be_nil
  end

  it "bounds idle storage independently for each large ring size" do
    pool = Kemal::HTTP2::Input::Pool.new
    sizes = { {8192, 0}, {16_384, 16}, {32_768, 8}, {65_535, 4} }
    sizes.each do |size, limit|
      (limit + 1).times { pool.recycle(Bytes.new(size)) }
    end
    sizes.each do |size, limit|
      limit.times { pool.take(size).not_nil!.size.should eq(size) }
      pool.take(size).should be_nil
    end
  end

  it "does not reopen a finished or cancelled upload on a late push" do
    input = Kemal::HTTP2::Input.new(1, Channel(Kemal::HTTP2::Event).new)
    input.push("kept".to_slice)
    input.finish
    input.push("late".to_slice)
    input.gets_to_end.should eq("kept")
    input.finish(cancelled: true)
    input.push("late".to_slice)
    input.@buffer.size.should eq(0)
    expect_raises(IO::Error, "Request cancelled") { input.read_byte }
  end

  it "limits buffered bytes, wraps the ring and credits consumed bytes" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    input = Kemal::HTTP2::Input.new(3, events)
    window = Kemal::HTTP2::Input::WINDOW
    data = Bytes.new(window) { |n| (n % 251).to_u8 }
    input.push(data)
    expect_raises(IO::Error) { input.push(Bytes[0]) }
    part = Bytes.new(32_768)
    input.read_fully(part)
    part.should eq(data[0, part.size])
    events.receive.should eq(Kemal::HTTP2::Consumed.new(3, part.size))
    input.push(part)
    input.finish
    input.gets_to_end.to_slice.should eq((data + part.size) + part)
  end

  it "grows a wrapped upload in order without crediting buffered bytes" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    input = Kemal::HTTP2::Input.new(5, events)
    data = Bytes.new(67_535) { |i| (i % 251).to_u8 }
    input.push(Bytes.empty)
    input.push(data[0, 3000])
    prefix = Bytes.new(2000)
    input.read_fully(prefix)
    prefix.should eq(data[0, 2000])
    input.push(data[3000, 2000])
    input.push(data[5000, 3000])
    input.push(data + 8000)
    expect_raises(IO::Error) { input.push(Bytes[0]) }
    select
    when events.receive
      fail "Buffered bytes returned stream credit"
    else
    end
    input.finish
    input.gets_to_end.to_slice.should eq(data + 2000)
  end

  it "returns EOF when the upload finishes without data" do
    input = Kemal::HTTP2::Input.new(7, Channel(Kemal::HTTP2::Event).new)
    input.finish
    input.read_byte.should be_nil
  end

  it "drops unread bytes on local close even after END_STREAM" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    input = Kemal::HTTP2::Input.new(3, events)
    input.push(Bytes.new(8192))
    input.finish
    input.closed?.should be_false
    input.close
    input.close
    input.closed?.should be_true
    input.@buffer.size.should eq(0)
    expect_raises(IO::Error) { input.read_byte }
    events.close
    events.receive?.should be_nil
  end

  it "releases the upload buffer after both the last read and END_STREAM" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    input = Kemal::HTTP2::Input.new(3, events)
    data = Bytes.new(32_768, 42_u8)
    input.push(data)
    input.finish
    output = Bytes.new(data.size)
    input.read_fully(output)
    output.should eq(data)
    input.@buffer.size.should eq(0)
    events.close
    events.receive?.should be_nil

    input = Kemal::HTTP2::Input.new(5, Channel(Kemal::HTTP2::Event).new(1))
    input.push(data)
    input.read_fully(output)
    input.finish
    input.@buffer.size.should eq(0)
    input.read_byte.should be_nil
  end

  it "wakes a pending read on reset even without an END_STREAM" do
    input = Kemal::HTTP2::Input.new(1, Channel(Kemal::HTTP2::Event).new)
    outcome = Channel(Bool).new(1)
    spawn do
      begin
        input.read_byte
        outcome.send(false)
      rescue IO::Error
        outcome.send(true)
      end
    end
    Fiber.yield
    input.finish(cancelled: true)
    select
    when cancelled = outcome.receive
      cancelled.should be_true
    when timeout(1.second)
      fail "Upload read stayed blocked after reset"
    end
  end

  it "releases reads waiting to return credit on EOF or cancellation" do
    [false, true].each do |cancelled|
      check_blocked_credit(cancelled)
    end
  end

  it "combines small reads into credit and reports a disconnected session" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    input = Kemal::HTTP2::Input.new(5, events)
    input.push(Bytes.new(32_768))
    input.read(Bytes.new(16_383)).should eq(16_383)
    select
    when events.receive
      fail "Stream credit returned below threshold"
    else
    end
    input.read_byte.should eq(0)
    events.receive.should eq(Kemal::HTTP2::Consumed.new(5, 16_384))
    events.close
    expect_raises(IO::Error, "Connection closed") { input.read(Bytes.new(16_384)) }
  end
end

private def check_blocked_credit(cancelled)
  events = Channel(Kemal::HTTP2::Event).new
  input = Kemal::HTTP2::Input.new(1, events)
  data = Bytes.new(16_384, 42_u8)
  input.push(data)
  output = Bytes.new(data.size)
  result = Channel(Int32 | Exception).new(1)
  spawn do
    begin
      result.send(input.read(output))
    rescue ex
      result.send(ex)
    end
  end
  deadline = Kemal::HTTP2.now + 1.second
  until input.@lock.synchronize { input.@size.zero? }
    fail "Read did not start" if Kemal::HTTP2.now >= deadline
    Fiber.yield
  end
  input.finish(cancelled: cancelled)
  select
  when count = result.receive
    if cancelled
      count.should be_a(IO::Error)
    else
      count.should eq(data.size)
      output.should eq(data)
    end
  when timeout(1.second)
    fail "Read stayed blocked returning credit after upload ended"
  end
ensure
  events.try &.close
end
