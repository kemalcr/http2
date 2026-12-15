require "spec"
require "../src/http2"

describe Kemal::HTTP2::Stream do
  it "only creates an input for a handler with an open request body" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    complete = Kemal::HTTP2::Stream.new(1, events)
    complete.finish_input
    complete.start_dispatch(receive_body: true)
    complete.input.should be_nil

    declined = Kemal::HTTP2::Stream.new(3, events)
    declined.start_dispatch
    declined.input.should be_nil
  end

  it "resumes a deferred provider once and marks EOF on the last slice" do
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    bytes = Bytes.new(2)
    flags = 0_u32
    stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(LibKemalH2::DEFERRED)
    output = Kemal::HTTP2::Output.new(1, "abc".to_slice, true)
    resumed = 0
    stream.queue_output(output) do
      resumed += 1
      stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(2)
    end
    resumed.should eq(1)
    bytes.should eq("ab".to_slice)
    flags.should eq(0)
    stream.deferred.should be_false
    stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(1)
    bytes[0].should eq('c'.ord)
    flags.should eq(LibKemalH2::EOF)
    stream.pending.should be_nil
  end

  it "preserves unread bytes after normal completion but cancels early responses and resets" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    cases = [
      {true, LibKemalH2::NO_ERROR, "body"},
      {false, LibKemalH2::NO_ERROR, nil},
      {true, LibKemalH2::CANCEL, nil},
    ]
    cases.each do |ended, code, expected|
      stream = Kemal::HTTP2::Stream.new(1, events)
      stream.start_dispatch(receive_body: true)
      input = stream.input.not_nil!
      input.push("body".to_slice)
      stream.finish_input if ended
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
    stream.start_dispatch(receive_body: true)
    input = stream.input.not_nil!
    input.push(Bytes.new(Kemal::HTTP2::Input::WINDOW))
    output = Kemal::HTTP2::Output.new(1, Bytes.new(32_768), false)
    stream.queue_output(output) { fail "unexpected provider wakeup" }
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
