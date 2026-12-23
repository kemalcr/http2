private class ObserveOutput
  include HTTP::Handler

  def initialize(@path : String)
  end

  def call(context : HTTP::Server::Context)
    if context.request.resource.starts_with?(@path)
      response = context.response
      response.output = IO::MultiWriter.new(response.output, IO::Memory.new)
    end
    call_next(context)
  end
end

# Wrap before Kemal counts HEAD bytes or between the counter and gzip.
use ObserveOutput.new("/wrapped/outer"), 0
use ObserveOutput.new("/wrapped/inner")

{% unless flag?(:without_zlib) %}
  get "/application-encoder" do |env|
    response = env.response
    writer = Compress::Gzip::Writer.new(response.output, sync_close: true)
    response.output = IO::MultiWriter.new(writer, IO::Memory.new, sync_close: true)
    response.headers["Content-Encoding"] = "gzip"
    raise "could not discard draft" unless response.discard_unsent_body
    "final"
  end
{% end %}

get "/wrapped/:mode" do |env|
  response = env.response
  mode = env.params.url["mode"]
  copy = IO::Memory.new
  response.output = IO::MultiWriter.new(response.output, copy, sync_close: mode == "forward")
  if mode == "inner-error"
    response.print "draft"
    raise "replace the wrapped response"
  elsif mode == "reset"
    response.print "draft"
    response.reset
  elsif mode.in?("forward", "discard", "outer", "inner", "inner-encoded")
    response.headers["Content-Encoding"] = "br" if mode == "inner-encoded"
    response.print "draft"
    raise "could not discard draft" unless response.discard_unsent_body
  end
  response.print "final"
  response.headers["X-Observed"] = copy.to_s
  response.headers["ETag"] = %("v2")
  if mode == "flush"
    response.flush
    response.print "-tail"
  end
  response.close if mode == "explicit"
  ""
end
