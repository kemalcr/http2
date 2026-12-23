# A handler ahead of Kemal's exception handler can still fail while doing
# application I/O, even though its client is connected and ready to read.
private class FailingStorage
  include HTTP::Handler

  def call(context : HTTP::Server::Context)
    case context.request.resource
    when "/storage-error", "/storage-error/late", "/storage-error/hint"
      response = context.response
      if context.request.resource.ends_with?("/hint")
        Kemal::HTTP2.early_hints(context, HTTP::Headers{"Link" => "</ready.css>"})
      end
      response.headers["X-Draft"] = "unavailable"
      response.print "unfinished"
      response.flush if context.request.resource.ends_with?("/late")
      raise IO::Error.new("unavailable storage")
    when "/client-error"
      raise HTTP::Server::ClientError.new("simulated client failure")
    else
      call_next(context)
    end
  end
end

use FailingStorage.new, 0
