module Kemal::HTTP2
  # Reserve handler capacity before passing control to the application.
  class Session
    private def admit_request(stream)
      limit = @server.max_streams
      if @draining || @stop.closed? || @streams.size > limit || @handlers.get >= limit
        stream.reject
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      unless Request.authority_matches?(stream)
        stream.reject
        reset(stream.id, LibKemalH2::PROTOCOL_ERROR)
        return
      end
      expectation = stream.headers["expect"]?
      if expectation && expectation.downcase != "100-continue"
        @last_id = stream.id
        stream.start_dispatch
        respond(Headers.new(stream.id, [{":status", "417"}], true))
        return
      end
      # Admit before sending 100 Continue or starting any application work.
      unless @server.reserve_handler
        stream.reject
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      start_handler(stream, expectation)
    end

    private def start_handler(stream, expectation)
      @handlers.add(1)
      @last_id = stream.id
      stream.start_dispatch
      if expectation && !stream.received_end
        respond(Headers.new(stream.id, [{":status", "100"}], final: false, interim: true))
      end
      stream.input = Input.new(stream.id, @events) unless stream.received_end
      @server.dispatch_stream(stream, @socket.remote_address, @socket.local_address) { finish_handler }
    rescue ex
      # Dispatch failed before the application fiber could take ownership.
      finish_handler(completed: false)
      raise ex
    end

    private def finish_handler(*, completed = true)
      @handlers.sub(1)
      @server.release_handler(completed: completed)
    end
  end
end
