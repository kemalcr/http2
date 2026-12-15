require "spec"
require "../src/http2"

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
