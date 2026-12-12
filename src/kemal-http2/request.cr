module Kemal::HTTP2
  # The stdlib's HTTP/1 parser only accepts HTTP/1 versions in its constructor.
  # Keep its method and resource validation, and report the negotiated version
  # on this request alone.
  class Request < HTTP::Request
    def version : String
      "HTTP/2.0"
    end

    def self.from_stream(stream : ::HTTP2::Stream, has_body : Bool) : self
      fields = stream.headers
      headers = HTTP::Headers.new
      fields.each do |name, values|
        next if name.starts_with?(':')
        if name == "cookie"
          headers[name] = values.join("; ")
        else
          headers[name] = values
        end
      end
      if authority = fields[":authority"]?
        headers["Host"] = authority
      end
      new(fields[":method"], fields[":path"], headers, has_body ? stream.data : nil)
    end
  end
end
