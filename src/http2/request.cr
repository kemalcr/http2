module Kemal::HTTP2
  # The stdlib's HTTP/1 parser only accepts HTTP/1 versions in its constructor.
  # Keep its method and resource validation, and report the negotiated version
  # on this request alone.
  class Request < HTTP::Request
    def version : String
      "HTTP/2.0"
    end

    # libnghttp2 checks the form of :path only when the scheme is http or
    # https. Any other scheme would hand an unchecked path to middleware.
    # A valid CONNECT request has no scheme.
    def self.valid_target?(stream : Stream) : Bool
      scheme = stream.scheme
      supported = {"https", "http"}.any? { |name| scheme.compare(name, case_insensitive: true) == 0 }
      (supported || (scheme.empty? && stream.method == "CONNECT")) && authority_matches?(stream)
    end

    # RFC 9113 §8.3.1. Most clients send just :authority. Only parse
    # authorities when the client supplied two different spellings.
    def self.authority_matches?(stream : Stream) : Bool
      authority = stream.authority
      host = stream.headers["Host"]?
      # Userinfo is not allowed in either field. Some versions of
      # libnghttp2 accept it as a valid character.
      return false if authority.try(&.includes?('@')) || host.try(&.includes?('@'))
      return true if !authority || !host || authority == host
      target = normalize_authority(authority, stream.scheme)
      !target.nil? && target == normalize_authority(host, stream.scheme)
    rescue
      # The URI and socket parsers raise several unrelated errors on hostile
      # input, such as an overflowing port or a scoped IPv6 address. An
      # escaped exception would end the session and all of its streams.
      false
    end

    private def self.normalize_authority(value, scheme)
      uri = URI.parse(scheme.empty? ? "//#{value}" : "#{scheme}://#{value}")
      return unless uri.path.empty? && !uri.query && !uri.fragment && !uri.userinfo
      uri.normalize!
      return unless host = uri.hostname
      return if host.empty?
      if host.includes?(':') && Socket::IPAddress.valid_v6?(host)
        host = Socket::IPAddress.new(host, 0).address
      end
      {host, uri.port}
    end

    def self.from_stream(stream : Stream) : self
      headers = stream.headers
      if cookies = headers.get?("cookie")
        headers["Cookie"] = cookies.join("; ")
      end
      if authority = stream.authority
        headers["Host"] = authority
      end
      # Crystal's HTTP/1.1 processor exposes a readable, empty body for
      # Content-Length 0. END_STREAM needs no upload buffer or window.
      body = stream.input
      if !body && headers["Content-Length"]?.try(&.to_i64?) == 0
        body = IO::Memory.new("")
      end
      request = new(stream.method, stream.path, headers, body)
      {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
        # Older HTTP::Request constructors add Content-Length to POST
        # and PUT when the body is nil. Keep the received fields intact.
        request.headers.delete("Content-Length") if !body && !headers.has_key?("Content-Length")
      {% end %}
      request
    end
  end
end
