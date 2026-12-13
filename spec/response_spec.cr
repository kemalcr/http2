require "spec"
require "../src/kemal-http2"

describe Kemal::HTTP2::Response do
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
