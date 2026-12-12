module Kemal::HTTP2
  # Keep version-specific RequestProcessor and address APIs together.
  class Server < HTTP::Server
    private def process_fallback(io)
      {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
        @processor.process(io, io)
      {% else %}
        @processor.process(io)
      {% end %}
    end

    private def context_for(request, response, remote, local)
      {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
        request.remote_address = remote
        request.local_address = local
        HTTP::Server::Context.new(request, response)
      {% else %}
        HTTP::Server::Context.new(request, response, remote_address: remote, local_address: local)
      {% end %}
    end
  end
end
