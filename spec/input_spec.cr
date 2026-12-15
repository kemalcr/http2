require "spec"
require "../src/http2"

describe Kemal::HTTP2::Input do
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
end
