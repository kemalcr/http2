require "kemal"

{% if compare_versions(Crystal::VERSION, "1.12.0") < 0 %}
  {% raise "kemal-http2 requires Crystal 1.12.0 or newer" %}
{% elsif flag?(:without_openssl) %}
  {% raise "kemal-http2 requires OpenSSL for TLS and ALPN" %}
{% else %}
  {% if compare_versions(Crystal::VERSION, "1.19.0") >= 0 %}
    require "sync/mutex"
    module Kemal::HTTP2
      alias Lock = Sync::Mutex
    end
  {% else %}
    require "mutex"
    module Kemal::HTTP2
      alias Lock = ::Mutex
    end
  {% end %}
  module Kemal::HTTP2
    # :nodoc:
    def self.now
      {% if Time.has_constant?(:Instant) %}
        Time.instant
      {% else %}
        Time.monotonic
      {% end %}
    end
  end
  require "./kemal-http2/*"
{% end %}

module Kemal::HTTP2
  # Install after registering middleware, before Kemal.run. Use a dedicated
  # TLS context since configuring ALPN changes the supplied context.
  def self.enable(tls : OpenSSL::SSL::Context::Server, **options) : Server
    config = Kemal.config
    raise ArgumentError.new("Kemal already has a server") if config.server
    {% if LibSSL::Options.has_constant?(:ENABLE_KTLS) %}
      ktls = LibSSL::Options::ENABLE_KTLS
      if ktls.value != 0 && tls.options.includes?(ktls)
        raise ArgumentError.new("kemal-http2 requires userspace TLS")
      end
    {% end %}
    server = Server.new(**options) do
      config.setup
      HTTP::Server.build_middleware(config.handlers)
    end
    Transport.configure(tls)
    config.ssl = tls
    config.server = server
  end
end
