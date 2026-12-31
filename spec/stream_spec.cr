require "spec"
require "../src/http2"

describe Kemal::HTTP2::Stream do
  it "keeps the first local reset while the session still owns the stream" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.reset(LibKemalH2::NO_ERROR)
    stream.reset
    stream.closed?.should be_true
    expect_raises(IO::Error) { stream.write(Bytes.empty, true) }
    expect_raises(IO::Error) { stream.submit([{":status", "200"}], true) }
    events.close
    events.receive.should eq(Kemal::HTTP2::Reset.new(1, LibKemalH2::NO_ERROR))
    events.receive?.should be_nil
  end

  it "reports a peer's cancellation without resolving a backtrace" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.start_dispatch(receive_body: true)
    stream.done(LibKemalH2::CANCEL)
    [
      -> { stream.input.not_nil!.read_byte; nil },
      -> { stream.write("body".to_slice, false) },
      -> { stream.submit([{":status", "200"}], true) },
    ].each do |action|
      error = expect_raises(IO::Error, /closed|cancelled/) { action.call }
      error.backtrace?.should be_nil
      error.inspect_with_backtrace.lines.size.should eq(1)
    end
  end

  it "recognizes both stream cancellation and connection teardown" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    stream = Kemal::HTTP2::Stream.new(1, events)
    other = Kemal::HTTP2::Stream.new(3, events)
    stream.finish_input
    stream.closed?.should be_false
    stream.done(LibKemalH2::CANCEL)
    stream.closed?.should be_true
    other.closed?.should be_false
    events.close
    other.closed?.should be_true
  end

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

  it "counts a full window of upload credit only before output or EOF" do
    events = Channel(Kemal::HTTP2::Event).new
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.record_upload_credit(32_767).should be_false
    stream.record_upload_credit(32_767).should be_false
    stream.record_upload_credit(32_768).should be_true
    stream.finish_input
    stream.record_upload_credit(32_768).should be_false

    copy = Kemal::HTTP2::Stream.new(3, events)
    copy.record_upload_credit(32_768).should be_false
    copy.queue_output(Kemal::HTTP2::Output.new(3, Bytes[1], false)) { fail "Unexpected resume" }
    copy.record_upload_credit(32_768).should be_false
    flags = 0_u32
    buffer = Bytes.new(1)
    copy.provide(buffer.to_unsafe, 1, pointerof(flags)).should eq(1)
    copy.pending.should be_nil
    # Clearing pending output must not re-enable window growth.
    copy.record_upload_credit(32_768).should be_false
  end

  it "acknowledges buffered output only after copying the last byte" do
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    output = Kemal::HTTP2::Output.new(1, "abc".to_slice, true, [{":status", "200"}])
    stream.queue_output(output) { fail "Unexpected resume" }
    buffer = Bytes.new(3)
    flags = 0_u32
    stream.provide(buffer.to_unsafe, 2, pointerof(flags)).should eq(2)
    # Observe the acknowledgement directly, without racing a writer fiber.
    select
    when stream.@sent.receive
      fail "Acknowledged a partial copy"
    else
    end
    stream.provide(buffer.to_unsafe + 2, 1, pointerof(flags)).should eq(1)
    select
    when stream.@sent.receive
    else
      fail "Missing acknowledgement after the last byte"
    end
    buffer.should eq("abc".to_slice)
    flags.should eq(LibKemalH2::EOF)
  end

  it "resumes a deferred provider once and marks EOF on the last slice" do
    events = Channel(Kemal::HTTP2::Event).new
    stream = Kemal::HTTP2::Stream.new(1, events)
    bytes = Bytes.new(2)
    flags = 0_u32
    stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(LibKemalH2::DEFERRED)
    written = Channel(Nil).new(1)
    spawn do
      stream.write("abc".to_slice, true)
      written.send(nil)
    end
    output = events.receive.as(Kemal::HTTP2::Output)
    resumed = 0
    stream.queue_output(output) do
      resumed += 1
      stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(2)
    end
    resumed.should eq(1)
    bytes.should eq("ab".to_slice)
    flags.should eq(0)
    stream.deferred.should be_false
    select
    when written.receive
      fail "Writer resumed before the last byte was copied"
    else
    end
    stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(1)
    bytes[0].should eq('c'.ord)
    flags.should eq(LibKemalH2::EOF)
    stream.pending.should be_nil
    stream.done(LibKemalH2::NO_ERROR)
    select
    when written.receive
    when timeout(1.second)
      fail "Normal completion lost the write acknowledgement"
    end
  end

  it "ignores an empty write but queues an empty EOF without waiting for a copy" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.write(Bytes.empty, false)
    stream.write(Bytes.empty, true)
    events.close
    events.receive.should eq(Kemal::HTTP2::Output.new(1, Bytes.empty, true))
    events.receive?.should be_nil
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

  it "releases a writer waiting for space on a full event queue" do
    [:body, :headers, :reset].each do |action|
      events = Channel(Kemal::HTTP2::Event).new(1)
      queued = Kemal::HTTP2::SocketInput.new(Bytes[42], 1)
      events.send(queued)
      stream = Kemal::HTTP2::Stream.new(1, events)
      result = Channel(Symbol).new(1)
      spawn do
        begin
          case action
          when :body    then stream.write("body".to_slice, true)
          when :headers then stream.submit([{":status", "200"}], true)
          when :reset   then stream.reset
          end
          result.send(:returned)
        rescue IO::Error
          result.send(:cancelled)
        end
      end
      Fiber.yield
      stream.done(LibKemalH2::CANCEL)
      select
      when outcome = result.receive
        outcome.should eq(action == :reset ? :returned : :cancelled)
      when timeout(1.second)
        fail "#{action} stayed blocked on a full queue after reset"
      end
      events.receive.should eq(queued)
    ensure
      events.try &.close
    end
  end

  it "drops unread upload and pending response buffers on cancellation" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    stream = Kemal::HTTP2::Stream.new(1, events)
    stream.start_dispatch(receive_body: true)
    input = stream.input.not_nil!
    input.push(Bytes.new(Kemal::HTTP2::Input::WINDOW))
    cancelled = Channel(Bool).new(1)
    spawn do
      begin
        stream.write(Bytes.new(32_768), false)
        cancelled.send(false)
      rescue IO::Error
        cancelled.send(true)
      end
    end
    output = events.receive.as(Kemal::HTTP2::Output)
    stream.queue_output(output) { fail "unexpected provider wakeup" }
    bytes = Bytes.new(4096)
    flags = 0_u32
    stream.provide(bytes.to_unsafe, bytes.size, pointerof(flags)).should eq(bytes.size)
    stream.done
    stream.pending.nil?.should be_true
    select
    when failed = cancelled.receive
      failed.should be_true
    when timeout(1.second)
      fail "Writer still waiting for a cancelled slice"
    end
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

  it "drops field names that alias a hyphenated name" do
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
    { {"x_forwarded_for", "127.0.0.1"}, {"x-forwarded-for", "192.0.2.1"}, {"x-forwarded_for", "127.0.0.1"},
     {"transfer_encoding", "chunked"}, {"x-id", "a_b"} }.each do |name, value|
      stream.receive_header(name.to_slice, value.to_slice, 4096) { }.should eq(0)
    end
    stream.headers.to_a.should eq([{"x-forwarded-for", ["192.0.2.1"]}, {"x-id", ["a_b"]}])
    # Dropped fields still use the header budget.
    stream.receive_header("a_b".to_slice, Bytes.new(4096), 4096) { }.should eq(LibKemalH2::TEMPORAL_CALLBACK_FAILURE)
  end

  it "keeps request metadata after native header slices are reused" do
    [{"GET", "https"}, {"PATCH", "HTTPS"}].each do |method, scheme|
      stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
      [{":method", method}, {":scheme", scheme}, {":path", "/test?q=1"},
       {":authority", "example.org"}, {"x-id", "123"}, {":other", "ignored"}].each do |key, text|
        name = key.to_slice.dup
        value = text.to_slice.dup
        stream.receive_header(name, value, 4096) { fail "Unexpected reset" }.should eq(0)
        name.fill(0_u8)
        value.fill(0_u8)
      end
      stream.method.should eq(method)
      stream.scheme.should eq(scheme)
      stream.path.should eq("/test?q=1")
      stream.authority.should eq("example.org")
      stream.headers.to_a.should eq([{"x-id", ["123"]}])
    end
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
