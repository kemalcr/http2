require "spec"
require "../src/http2"

private def request_stream(scheme, authority, host)
  stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
  stream.receive_header(":scheme".to_slice, scheme.to_slice, 1024) { fail "unexpected reset" }
  stream.authority = authority
  stream.headers["Host"] = host if host
  stream
end

describe Kemal::HTTP2::Request do
  it "keeps omitted lengths absent for bodyless requests" do
    %w(GET POST PUT PATCH).each do |method|
      stream = request_stream("https", "example.org", nil)
      stream.method = method
      stream.path = "/"
      stream.finish_input
      stream.start_dispatch(receive_body: true)
      request = Kemal::HTTP2::Request.from_stream(stream)
      request.body.should be_nil
      request.content_length.should be_nil
      request.headers.has_key?("Content-Length").should be_false
    end
  end

  it "provides a fresh empty body for a declared zero length" do
    stream = request_stream("https", "example.org", nil)
    stream.method = "POST"
    stream.path = "/"
    stream.finish_input
    stream.start_dispatch(receive_body: true)
    stream.headers["Content-Length"] = "00"
    2.times do
      request = Kemal::HTTP2::Request.from_stream(stream)
      request.headers["Content-Length"].should eq("00")
      body = request.body.not_nil!
      body.read_byte.should be_nil
      body.close
    end
    stream.input.should be_nil
  end

  it "keeps a streaming body and combines only cookie crumbs" do
    stream = request_stream("https", "Example.org:443", "example.org")
    stream.method = "POST"
    stream.path = "/echo?name=one&name=two"
    stream.headers["Cookie"] = ["a=1", "b=two"]
    stream.headers["X-Tag"] = ["one", "two"]
    stream.start_dispatch(receive_body: true)
    request = Kemal::HTTP2::Request.from_stream(stream)
    request.body.should be(stream.input)
    request.headers["Host"].should eq("Example.org:443")
    request.headers.get("Cookie").should eq(["a=1; b=two"])
    request.cookies["b"].value.should eq("two")
    request.headers.get("X-Tag").should eq(["one", "two"])
    request.query_params.fetch_all("name").should eq(["one", "two"])
  end

  it "compares supplied authorities using the request scheme and normalized host" do
    request = Kemal::HTTP2::Request
    request.authority_matches?(request_stream("https", "example.org", nil)).should be_true
    request.authority_matches?(request_stream("https", nil, "example.org")).should be_true
    request.authority_matches?(request_stream("https", "EXAMPLE.org:443", "example.org")).should be_true
    request.authority_matches?(request_stream("http", "example.org", "EXAMPLE.org:80")).should be_true
    request.authority_matches?(request_stream("https", "[::1]", "[0:0:0:0:0:0:0:1]:443")).should be_true
    request.authority_matches?(request_stream("https", "example.org", "example.org:80")).should be_false
    request.authority_matches?(request_stream("https", "example.org", "other.example.org")).should be_false
  end

  it "accepts only http and https targets, or CONNECT without a scheme" do
    request = Kemal::HTTP2::Request
    %w(https http HTTPS).each do |scheme|
      request.valid_target?(request_stream(scheme, "example.org", nil)).should be_true
    end
    ["ftp", "httpsx", ""].each do |scheme|
      request.valid_target?(request_stream(scheme, "example.org", nil)).should be_false
    end
    tunnel = request_stream("", "example.org:443", nil)
    tunnel.method = "CONNECT"
    request.valid_target?(tunnel).should be_true
    request.valid_target?(request_stream("https", "example.org", "other.example.org")).should be_false
  end

  it "rejects userinfo in either authority field" do
    request = Kemal::HTTP2::Request
    request.authority_matches?(request_stream("https", "user@example.org", nil)).should be_false
    request.authority_matches?(request_stream("https", nil, "user@example.org")).should be_false
    request.authority_matches?(request_stream("https", "user@example.org", "user@example.org")).should be_false
  end

  it "treats authorities that cannot be parsed as a mismatch" do
    ["example.org:99999999999", "example.org:2147483648", "example.org:x", "a%25b[::1]", "[::1", ":", "%zz"].each do |value|
      Kemal::HTTP2::Request.authority_matches?(request_stream("https", value, "example.org")).should be_false
      Kemal::HTTP2::Request.authority_matches?(request_stream("https", "example.org", value)).should be_false
    end
  end
end
