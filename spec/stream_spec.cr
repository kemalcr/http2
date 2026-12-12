require "spec"
require "../src/kemal-http2"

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
