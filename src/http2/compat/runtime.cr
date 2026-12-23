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
  {% if Time.has_constant?(:Instant) %}
    alias Instant = Time::Instant

    # :nodoc:
    def self.now : Time::Instant
      Time.instant
    end
  {% else %}
    alias Instant = Time::Span

    # :nodoc:
    def self.now : Time::Span
      Time.monotonic
    end
  {% end %}
end
