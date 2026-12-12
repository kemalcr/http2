require "kemal"

{% if compare_versions(Crystal::VERSION, "1.19.0") < 0 %}
  {% raise "kemal-http2 requires Crystal 1.19.0 or newer" %}
{% elsif flag?(:without_openssl) %}
  {% raise "kemal-http2 requires OpenSSL for TLS and ALPN" %}
{% else %}
  require "http2"
  require "./kemal-http2/*"
{% end %}

module Kemal::HTTP2
  # Install after registering middleware, before Kemal.run. Use a dedicated
  # TLS context since configuring ALPN changes the supplied context.
  def self.enable(tls : OpenSSL::SSL::Context::Server) : Server
    config = Kemal.config
    raise ArgumentError.new("Kemal already has a server") if config.server
    config.setup
    server = Server.new(HTTP::Server.build_middleware(config.handlers))
    tls.alpn_protocol = "h2"
    config.ssl = tls
    config.server = server
  end
end
