require "kemal"

{% if compare_versions(Crystal::VERSION, "1.12.0") < 0 %}
  {% raise "kemal-http2 requires Crystal 1.12.0 or newer" %}
{% elsif flag?(:without_openssl) %}
  {% raise "kemal-http2 requires OpenSSL for TLS and ALPN" %}
{% else %}
  require "./kemal-http2/compat/runtime"
  require "./kemal-http2/compat/openssl"
  require "./kemal-http2/compat/compress_handler"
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
      # Kemal 1.15.0 installs Crystal's compressor directly. Leave custom
      # handlers and versions that already provide their own wrapper alone.
      handlers = config.handlers.map do |handler|
        handler.class == HTTP::CompressHandler ? CompressHandler.new : handler
      end
      HTTP::Server.build_middleware(handlers)
    end
    Transport.configure(tls)
    config.ssl = tls
    config.server = server
  end
end
