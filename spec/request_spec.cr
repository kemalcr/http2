require "spec"
require "../src/kemal-http2"

private def request_stream(scheme, authority, host)
  stream = Kemal::HTTP2::Stream.new(1, Channel(Kemal::HTTP2::Event).new)
  stream.receive_header(":scheme".to_slice, scheme.to_slice, 1024) { fail "unexpected reset" }
  stream.authority = authority
  stream.headers["Host"] = host if host
  stream
end

describe Kemal::HTTP2::Request do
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
end
