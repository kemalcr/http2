require "spec"
require "../src/http2"

describe Kemal::HTTP2::Response do
  it "preserves the encoding of an output wrapper when replacing a response" do
    events = Channel(Kemal::HTTP2::Event).new(1)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.output = IO::Memory.new
    response.headers["Content-Encoding"] = "gzip"
    response.content_length = 128
    response.discard_unsent_body.should be_true
    response.headers["Content-Length"]?.should be_nil
    response.headers["Content-Encoding"].should eq("gzip")
  end

  it "keeps the committed length when buffered output can no longer be discarded" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    response = Kemal::HTTP2::Response.new(Kemal::HTTP2::Stream.new(1, events), false)
    response.content_length = 6
    response.headers["ETag"] = %("committed")
    response.flush
    response.discard_unsent_body.should be_false
    response.headers["ETag"].should eq(%("committed"))
    response.headers["Content-Length"].should eq("6")
    expect_raises(IO::Error, "Incomplete response") { response.close }
  end

  it "checks for missing bytes even if middleware deletes the committed length" do
    events = Channel(Kemal::HTTP2::Event).new(2)
    stream = Kemal::HTTP2::Stream.new(1, events)
    response = Kemal::HTTP2::Response.new(stream, false)
    response.content_length = 6
    response.flush
    response.headers.delete("Content-Length")
    expect_raises(IO::Error, "Incomplete response") { response.close }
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
