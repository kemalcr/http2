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

describe Kemal::HTTP2::Stream do
  it "preserves unread bytes after normal completion but cancels early responses and resets" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    cases = [
      {true, LibKemalH2::NO_ERROR, "body"},
      {false, LibKemalH2::NO_ERROR, nil},
      {true, LibKemalH2::CANCEL, nil},
    ]
    cases.each do |ended, code, expected|
      stream = Kemal::HTTP2::Stream.new(1, events)
      input = Kemal::HTTP2::Input.new(1, events)
      stream.input = input
      input.push("body".to_slice)
      stream.received_end = ended
      input.finish if ended
      stream.done(code)
      if expected
        input.gets_to_end.should eq(expected)
        input.read_byte.should be_nil
      else
        expect_raises(IO::Error, "Request cancelled") { input.read_byte }
      end
      input.@buffer.size.should eq(0)
    end
  end

  it "drops unread upload and pending response buffers on cancellation" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    stream = Kemal::HTTP2::Stream.new(1, events)
    input = Kemal::HTTP2::Input.new(1, events)
    stream.input = input
    input.push(Bytes.new(Kemal::HTTP2::Input::WINDOW))
    stream.pending = Kemal::HTTP2::Output.new(1, Bytes.new(32_768), false)
    stream.done
    stream.pending.nil?.should be_true
    input.@buffer.size.should eq(0)
    expect_raises(IO::Error, "Request cancelled") { input.read_byte }
  end

  it "never dispatches rejected streams or a second handler for trailers" do
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    stream.dispatch_state.pending?.should be_true
    stream.reject
    expect_raises(IO::Error) { stream.start_dispatch }
    stream.dispatch_state.rejected?.should be_true

    active = Kemal::HTTP2::Stream.new(3, Channel(Kemal::HTTP2::Event).new)
    active.start_dispatch
    active.receive_header("x-trailer".to_slice, "value".to_slice, 1024) { fail "unexpected reset" }
    active.headers.has_key?("x-trailer").should be_false
    expect_raises(IO::Error) { active.start_dispatch }
    active.dispatch_state.started?.should be_true
  end

  it "accepts the exact header budget and reports a stream-local failure only once" do
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    codes = [] of UInt32
    name = "x-id".to_slice
    value = "42".to_slice
    limit = name.size + value.size + 32
    stream.receive_header(name, value, limit) { |code| codes << code }.should eq(0)
    stream.headers["x-id"].should eq("42")
    codes.should be_empty

    stream.start_dispatch
    result = stream.receive_header(name, value, limit) { |code| codes << code }
    stream.dispatch_state.rejected?.should be_true
    result.should eq(LibKemalH2::TEMPORAL_CALLBACK_FAILURE)
    stream.receive_header(name, value, limit) { |code| codes << code }.should eq(0)
    codes.should eq([LibKemalH2::CANCEL])
    stream.headers.get("x-id").should eq(["42"])
  end
end
