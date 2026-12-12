require "kemal"

{% if compare_versions(Crystal::VERSION, "1.12.0") < 0 %}
  {% raise "kemal-http2 requires Crystal 1.12.0 or newer" %}
{% elsif flag?(:without_openssl) %}
  {% raise "kemal-http2 requires OpenSSL for TLS and ALPN" %}
{% else %}
  require "./kemal-http2/compat/runtime"
  require "./kemal-http2/compat/openssl"
  require "./kemal-http2/*"
{% end %}

module Kemal::HTTP2
  # Install after registering middleware, before Kemal.run. Use a dedicated
  # TLS context since configuring ALPN changes the supplied context.
  def self.enable(tls : OpenSSL::SSL::Context::Server, **options) : Server
    config = Kemal.config
    raise ArgumentError.new("Kemal already has a server") if config.server
    Transport.validate(tls)
    server = Server.new(**options) do
      config.setup
      HTTP::Server.build_middleware(config.handlers)
    end
    Transport.configure(tls)
    config.ssl = tls
    config.server = server
  end
end
