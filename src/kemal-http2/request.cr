module Kemal::HTTP2
  # The stdlib's HTTP/1 parser only accepts HTTP/1 versions in its constructor.
  # Keep its method and resource validation, and report the negotiated version
  # on this request alone.
  class Request < HTTP::Request
    def version : String
      "HTTP/2.0"
    end

    def self.from_stream(stream : Stream) : self
      headers = stream.headers
      if cookies = headers.get?("cookie")
        headers["Cookie"] = cookies.join("; ")
      end
      if authority = stream.authority
        headers["Host"] = authority
      end
      new(stream.method, stream.path, headers, stream.input)
    end
  end
end
