require "spec"
require "../src/http2"

private def next_response_event(events)
  select
  when event = events.receive
    event
  when timeout(1.second)
    fail "Missing response event"
  end
end

describe Kemal::HTTP2::Response do
  it "starts each response with independent headers and restores its own output on reset" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    first = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    second = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(3, events), false)
    original = first.output
    first.status_code = 202
    first.headers["X-Draft"] = "draft"
    first.output = IO::Memory.new
    second.version.should eq("HTTP/2.0")
    second.status_code.should eq(200)
    second.headers.empty?.should be_true
    second.headers_sent?.should be_false
    second.output.same?(original).should be_false
    first.reset
    first.output.same?(original).should be_true
    first.status_code.should eq(200)
    first.headers.empty?.should be_true
    first.close
    second.close
    next_response_event(events).as(Kemal::HTTP2::Headers).id.should eq(1)
    next_response_event(events).as(Kemal::HTTP2::Headers).id.should eq(3)
  end

  it "releases a large output after the final copy and never after a cancelled copy" do
    {false, true}.each do |cancel|
      events = Channel(Kemal::HTTP2::Event).new(2)
      stream = Kemal::HTTP2::Stream.new(1, events)
      pool = Kemal::HTTP2::BufferPool.new
      response = Kemal::HTTP2::Response.new(stream, false, pool)
      output = response.output.as(HTTP::Server::Response::Output)
      output.buffer_size = 32_768
      source = Bytes.new(16_384) { |i| (i % 251).to_u8 }
      response.write(source)
      result = Channel(Exception?).new(1)
      spawn do
        begin
          response.close
          result.send(nil)
        rescue ex
          result.send(ex)
        end
      end

      chunk = next_response_event(events).as(Kemal::HTTP2::Output)
      address = chunk.bytes.to_unsafe.address
      stream.queue_output(chunk) { fail "Unexpected resume" }
      flags = 0_u32
      bytes = Bytes.new(source.size)
      n = bytes.size - 1
      stream.provide(bytes.to_unsafe, n, pointerof(flags)).should eq(n)
      pool.take(32_768).should be_nil
      if cancel
        stream.done(LibKemalH2::CANCEL)
      else
        stream.provide(bytes.to_unsafe + n, 1, pointerof(flags)).should eq(1)
        bytes.should eq(source)
      end
      select
      when error = result.receive
        if cancel
          error.should be_a(IO::Error)
        else
          error.should be_nil
          output.@out_buffer.null?.should be_true
          expect_raises(ArgumentError) { output.buffer_size = 512 }
          cleared = pool.take(32_768).not_nil!
          cleared.to_unsafe.address.should eq(address)
          cleared.all?(&.zero?).should be_true
        end
      when timeout(1.second)
        fail "Buffered writer did not finish"
      end
      response.close
      pool.take(32_768).should be_nil
    end
  end

  it "reuses upload storage on response growth and keeps it across a reset" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    pool = Kemal::HTTP2::BufferPool.new
    input = Kemal::HTTP2::Input.new(1, events, pool)
    input.push(Bytes.new(32_768, 42_u8))
    address = input.@buffer.to_unsafe.address
    input.close
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(3, events), false, pool)
    output = response.output.as(HTTP::Server::Response::Output)
    output.buffer_size = 32_768
    response.print "a"
    response.print "b" * 5000
    output.@out_buffer.address.should eq(address)
    response.reset
    pool.take(32_768).should be_nil
    response.close
    pool.take(32_768).not_nil!.all?(&.zero?).should be_true
  end

  it "never recycles a direct write supplied by the caller" do
    pool = Kemal::HTTP2::BufferPool.new
    events = Channel(Kemal::HTTP2::Event).new(2)
    stream = Kemal::HTTP2::Stream.new(1, events)
    response = Kemal::HTTP2::Response.new(stream, false, pool)
    response.output.as(HTTP::Server::Response::Output).buffer_size = 32_768
    payload = Bytes.new(32_768, 91_u8)
    done = Channel(Nil).new(1)
    spawn do
      response.write(payload)
      response.close
      done.send(nil)
    end
    next_response_event(events).should be_a(Kemal::HTTP2::Headers)
    chunk = next_response_event(events).as(Kemal::HTTP2::Output)
    chunk.bytes.to_unsafe.should eq(payload.to_unsafe)
    stream.queue_output(chunk) { fail "Unexpected resume" }
    flags = 0_u32
    copied = Bytes.new(payload.size)
    stream.provide(copied.to_unsafe, copied.size, pointerof(flags)).should eq(copied.size)
    select
    when done.receive
    when timeout(1.second)
      fail "Direct write did not finish"
    end
    pool.take(32_768).should be_nil
    payload.should eq(copied)
  end

  it "keeps a shallow copy's buffer out of the cache" do
    pool = Kemal::HTTP2::BufferPool.new
    stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new(2))
    response = Kemal::HTTP2::Response.new(stream, false, pool)
    output = response.output.as(HTTP::Server::Response::Output)
    output.buffer_size = 32_768
    response.print "a" * 5000
    copy = output.dup
    response.reset
    response.close
    pool.take(32_768).should be_nil
    copy.@out_buffer[0].should eq(97_u8)
  end

  it "buffers small writes without reserving a full response block" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    output = response.output.as(HTTP::Server::Response::Output)
    limit = output.buffer_size
    output.write_byte(65_u8)
    output.@buffer_size.should eq(129)
    response.print "b" * 128
    output.@buffer_size.should eq(129)
    response.headers_sent?.should be_false
    response.print "b" * (1024 - 129)
    output.buffer_size.should eq(limit)
    output.@buffer_size.should eq(1025)
    output.buffer_size = limit
    expect_raises(ArgumentError) { output.buffer_size = 512 }
    expect_raises(ArgumentError) { output.buffer_size = 1025 }
    response.headers_sent?.should be_false
    output.write_byte(67_u8)
    output.@buffer_size.should eq(1025)
    output.write_byte(67_u8)
    output.@buffer_size.should eq(4097)
    output.buffer_size.should eq(limit)
    output.buffer_size = limit
    expect_raises(ArgumentError) { output.buffer_size = 4097 }
    response.print "d" * (4097 - 1026)
    response.headers_sent?.should be_false
    output.@buffer_size.should eq(4097)
    output.write_byte(69_u8)
    output.@buffer_size.should eq(limit)
    response.print "f" * (limit - 4098)
    response.headers_sent?.should be_false
    response.discard_unsent_body.should be_true
    response.close
    events.receive.as(Kemal::HTTP2::Headers).fields.should eq([{":status", "200"}, {"content-length", "0"}])
  end

  it "skips intermediate buffers when a tiny response grows past 1 KiB" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    output = response.output.as(HTTP::Server::Response::Output)
    response.print "a" * 128
    output.@buffer_size.should eq(129)
    response.print "b" * 1024
    output.@buffer_size.should eq(4097)
    response.headers_sent?.should be_false
    Bytes.new(output.@out_buffer, output.@out_count).should eq(("a" * 128 + "b" * 1024).to_slice)
    response.discard_unsent_body.should be_true
    response.close
  end

  it "buffers single 1 KiB and 4 KiB writes across resets under a custom limit" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    output = response.output.as(HTTP::Server::Response::Output)
    output.buffer_size = 5000
    response.print "a" * 1024
    output.@buffer_size.should eq(1025)
    response.reset
    output.buffer_size.should eq(5000)
    response.print "b" * 4096
    output.@buffer_size.should eq(4097)
    response.reset
    output.buffer_size.should eq(5000)
    response.print "c" * 4097
    output.@buffer_size.should eq(5000)
    response.print "d" * 903
    response.headers_sent?.should be_false
    response.discard_unsent_body.should be_true
    response.close
  end

  it "keeps a smaller configured output limit across a reset" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    output = response.output.as(HTTP::Server::Response::Output)
    output.buffer_size = 128
    response.print "a" * 127
    response.reset
    output.buffer_size.should eq(128)
    response.print "b" * 64
    response.print "c" * 64
    response.headers_sent?.should be_false
    response.discard_unsent_body.should be_true
    response.close
  end

  it "keeps counting HEAD output across a reset and a flush" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), true)
    response.output = Kemal::HeadRequestHandler::NullIO.new(response)
    response.print "draft"
    response.reset
    response.print "first"
    response.flush
    response.headers_sent?.should be_false
    response.discard_unsent_body.should be_true
    response.print "final" * 8192
    response.close
    events.close
    headers = events.receive.as(Kemal::HTTP2::Headers)
    headers.fields.should eq([{":status", "200"}, {"content-length", "40960"}])
    headers.final.should be_true
    events.receive?.should be_nil
  end

  it "publishes a buffered response in one event and waits for the last byte" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    stream = Kemal::HTTP2::Stream.new(1, events)
    response = Kemal::HTTP2::Response.new(stream, false)
    response.print "abc"
    response.headers["X-Late"] = "yes"
    closed = Channel(Nil).new(1)
    spawn do
      response.close
      closed.send(nil)
    end
    output = events.receive.as(Kemal::HTTP2::Output)
    output.fields.should eq([{":status", "200"}, {"x-late", "yes"}, {"content-length", "3"}])
    output.final.should be_true
    stream.queue_output(output) { fail "Unexpected resume" }
    # The peer can hold its window at zero before the first provider call.
    output.fields.not_nil!.should be_empty
    pending = stream.pending.not_nil!
    pending.fields.should be_nil
    pending.bytes.to_unsafe.should eq(output.bytes.to_unsafe)
    buffer = Bytes.new(3)
    flags = 0_u32
    stream.provide(buffer.to_unsafe, 2, pointerof(flags)).should eq(2)
    flags.should eq(0)
    select
    when closed.receive
      fail "Closed before the last byte was copied"
    else
    end
    stream.provide(buffer.to_unsafe + 2, 1, pointerof(flags)).should eq(1)
    buffer.should eq("abc".to_slice)
    flags.should eq(LibKemalH2::EOF)
    select
    when closed.receive
    when timeout(1.second)
      fail "Buffered close did not finish"
    end
    response.headers["X-Late"].should eq("yes")
    events.close
    events.receive?.should be_nil
  end

  it "cannot reset a committed or closed response for another final status" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.status_code = 201
    response.flush
    expect_raises(IO::Error) { response.reset }
    response.headers_sent?.should be_true
    response.status_code.should eq(201)
    response.close
    expect_raises(IO::Error) { response.reset }
    response.closed?.should be_true
    events.close
    events.receive.as(Kemal::HTTP2::Headers).fields.should eq([{":status", "201"}])
    events.receive.as(Kemal::HTTP2::Output).final.should be_true
    events.receive?.should be_nil
  end

  it "does not reopen a completed header-only response" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), true)
    response.status_code = 204
    response.close
    expect_raises(IO::Error) { response.reset }
    response.closed?.should be_true
    response.status_code.should eq(204)
    events.close
    events.receive.as(Kemal::HTTP2::Headers).final.should be_true
    events.receive?.should be_nil
  end

  it "can reset a draft after a hint without publishing its cookies or body" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.status_code = 202
    response.cookies["draft"] = HTTP::Cookie.new("draft", "old")
    response.headers["X-Draft"] = "old"
    response.print "draft"
    response.early_hints(HTTP::Headers{"Link" => "</one.css>"}).should be_true
    response.reset
    response.close
    events.close
    events.receive.as(Kemal::HTTP2::Headers).interim.should be_true
    final = events.receive.as(Kemal::HTTP2::Headers)
    final.fields.should eq([{":status", "200"}, {"content-length", "0"}])
    final.final.should be_true
    events.receive?.should be_nil
  end

  it "preserves repeated fields and drops nominated names for hints and final headers" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    headers = response.headers
    headers["Connection"] = "X-Powered-By, X-Drop"
    headers["X-Powered-By"] = "Kemal"
    headers["x-dRoP"] = "ignored"
    headers["Content-Type"] = " text/plain\t"
    headers["Date"] = "Thu, 31 Dec 2026 00:00:00 GMT"
    headers.add("X-Extra", "one")
    headers.add("X-Extra", " two ")
    headers["Content-Length"] = "0"
    response.early_hints(headers).should be_true
    response.close
    common = [{"content-type", "text/plain"}, {"date", "Thu, 31 Dec 2026 00:00:00 GMT"},
              {"x-extra", "one"}, {"x-extra", "two"}]
    hint = next_response_event(events).as(Kemal::HTTP2::Headers)
    hint.fields.should eq([{":status", "103"}] + common)
    final = next_response_event(events).as(Kemal::HTTP2::Headers)
    final.fields.should eq([{":status", "200"}] + common + [{"content-length", "0"}])
  end

  it "replaces an invalid Content-Length before committing the headers" do
    ["", "-1", "+3", "3x", "9223372036854775808", ["3", "4"], "3, 4", "3,"].each do |value|
      events = Channel(Kemal::HTTP2::Event).new(2)
      response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
      response.headers["Content-Length"] = value
      response.headers["X-Draft"] = "drop"
      response.flush
      event = events.receive.as(Kemal::HTTP2::Headers)
      event.fields.should eq([{":status", "500"}, {"content-length", "0"}])
      event.final.should be_true
      response.close
    end
  end

  it "answers 500 when libnghttp2 could not send the header block" do
    {60_000 => "200", 65_536 => "500"}.each do |size, status|
      events = Channel(Kemal::HTTP2::Event).new(3)
      response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
      context = HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), response)
      headers = HTTP::Headers{"X-Large" => "x" * size}
      # A hint is optional, so it is skipped instead.
      Kemal::HTTP2.early_hints(context, headers).should eq(status == "200")
      events.receive.as(Kemal::HTTP2::Headers).interim.should be_true if status == "200"
      response.headers.merge!(headers)
      response.close
      final = events.receive.as(Kemal::HTTP2::Headers)
      final.fields.first.should eq({":status", status})
      final.fields.any? { |name, _| name == "x-large" }.should eq(status == "200")
      final.final.should be_true
    end
  end

  it "combines matching field lines and list members into one checked length" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.headers["Content-Length"] = [" 3\t", "3, 3"]
    response.flush
    event = events.receive.as(Kemal::HTTP2::Headers)
    event.fields.should eq([{":status", "200"}, {"content-length", "3"}])
    event.final.should be_false
    expect_raises(IO::Error, "Incomplete response") { response.close }
  end

  it "rejects a buffered length mismatch before sending a successful status" do
    [0, 2, 4].each do |length|
      events = Channel(Kemal::HTTP2::Event).new(2)
      response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
      response.content_length = length
      response.print "abc"
      response.close
      event = events.receive.as(Kemal::HTTP2::Headers)
      event.fields.should eq([{":status", "500"}, {"content-length", "0"}])
      event.final.should be_true
    end
  end

  it "ignores lengths excluded from the final header block" do
    [{200, true}, {204, false}, {205, false}].each do |status, streamed|
      events = Channel(Kemal::HTTP2::Event).new(2)
      response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
      response.status_code = status
      response.headers["Connection"] = "Content-Length" if streamed
      response.headers["Content-Length"] = "invalid"
      response.close
      event = events.receive.as(Kemal::HTTP2::Headers)
      event.fields.should eq([{":status", status.to_s}])
      event.final.should eq(!streamed)
      events.receive.as(Kemal::HTTP2::Output).final.should be_true if streamed
    end
  end

  it "preserves the encoding of an output wrapper when replacing a response" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.output = IO::Memory.new
    response.headers["Content-Encoding"] = "gzip"
    response.content_length = 128
    response.discard_unsent_body.should be_true
    response.headers["Content-Length"]?.should be_nil
    response.headers["Content-Encoding"].should eq("gzip")
    response.output = IO::MultiWriter.new(response.output, IO::Memory.new)
    response.discard_unsent_body.should be_true
    response.headers["Content-Encoding"].should eq("gzip")
  end

  it "keeps the committed length when buffered output can no longer be discarded" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.content_length = 6
    response.headers["ETag"] = %("committed")
    response.headers["Content-Digest"] = "committed"
    response.flush
    response.discard_unsent_body.should be_false
    response.headers["ETag"].should eq(%("committed"))
    response.headers["Content-Digest"].should eq("committed")
    response.headers["Content-Length"].should eq("6")
    expect_raises(IO::Error, "Incomplete response") { response.close }
  end

  it "checks for missing bytes even if middleware deletes the committed length" do
    events = Channel(Kemal::HTTP2::Event).new(4)
    stream = Kemal::HTTP2::Stream.new(1, events)
    response = Kemal::HTTP2::Response.new(stream, false)
    response.content_length = 6
    response.flush
    response.headers.delete("Content-Length")
    expect_raises(IO::Error, "Incomplete response") { response.close }
    stream.closed?.should be_true
    stream.reset
    response.close
    events.close
    events.receive.as(Kemal::HTTP2::Headers).final.should be_false
    events.receive.should eq(Kemal::HTTP2::Reset.new(1))
    events.receive?.should be_nil
  end

  it "queues hints only before the final HTTP/2 headers" do
    request = HTTP::Request.new("GET", "/")
    hints = HTTP::Headers{"Link" => "</page.css>; rel=preload"}
    io = IO::Memory.new
    http1 = HTTP::Server::Context.new(request, HTTP::Server::Response.new(io))
    Kemal::HTTP2.early_hints(http1, hints).should be_false
    io.size.should eq(0)

    events = Channel(Kemal::HTTP2::Event).new(5)
    stream = Kemal::HTTP2::Stream.new(1, events)
    response = Kemal::HTTP2::Response.new(stream, false)
    http2 = HTTP::Server::Context.new(request, response)
    Kemal::HTTP2.early_hints(http2, hints).should be_true
    response.status_code = 201
    response.flush
    Kemal::HTTP2.early_hints(http2, hints).should be_false
    response.close
    Kemal::HTTP2.early_hints(http2, hints).should be_false
    events.close
    events.receive.as(Kemal::HTTP2::Headers).interim.should be_true
    events.receive.as(Kemal::HTTP2::Headers).interim.should be_false
    events.receive.as(Kemal::HTTP2::Output).final.should be_true
    events.receive?.should be_nil
  end
end
