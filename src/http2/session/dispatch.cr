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
      # RFC 9110 §§5.6.1, 10.1.1. Check every member before sending a
      # single 100, even when multiple field lines were combined.
      expects_continue = false
      if expectations = stream.headers["expect"]?
        expectations.split(',') do |member|
          token = member.strip(" \t")
          next if token.empty?
          unless token.compare("100-continue", case_insensitive: true) == 0
            @last_id = stream.id
            stream.start_dispatch
            respond(Headers.new(stream.id, [{":status", "417"}], true))
            return
          end
          expects_continue = true
        end
      end
      # Admit before sending 100 Continue or starting any application work.
      unless @server.reserve_handler
        stream.reject
        reset(stream.id, LibKemalH2::REFUSED_STREAM)
        return
      end
      start_handler(stream, expects_continue)
    end

    private def start_handler(stream, expects_continue)
      @handlers.add(1)
      @last_id = stream.id
      stream.start_dispatch(receive_body: true)
      if expects_continue && stream.input
        respond(Headers.new(stream.id, [{":status", "100"}], final: false, interim: true))
      end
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
