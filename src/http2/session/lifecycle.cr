module Kemal::HTTP2
  # Bound both local shutdown and the wait for a peer's final TLS records.
  class Session
    def stop
      @stop.close
    end

    def force_close
      @abort.close
      @transport.raw.close
    rescue IO::Error
    end

    private def drain
      return if @draining
      @draining = true
      check LibKemalH2.goaway(@native, 0, @last_id, LibKemalH2::NO_ERROR, nil, 0)
    end

    # A new stream, idle period or header block can start between checks.
    # Bound the next wait by the shortest possible new deadline, without
    # scanning all streams on every event. Keep the old one-second resolution.
    private def check_interval
      Math.max(1.second, {1.minute, @server.idle_timeout, @server.headers_timeout, @server.stream_timeout}.min)
    end

    private def expire(now = Kemal::HTTP2.now) : Instant
      wait = check_interval
      # No other frame can interrupt a header block (RFC 9113 §6.10), so a
      # slow one stalls the peer's whole connection, not only its stream.
      if since = @header_since
        remaining = @server.headers_timeout - (now - since)
        if remaining <= Time::Span.zero
          @header_since = nil
          @server.record_header_timeout
          check LibKemalH2.terminate(@native, LibKemalH2::ENHANCE_YOUR_CALM)
        else
          wait = Math.min(wait, remaining)
        end
      end
      # PING and other connection frames do not extend the idle period.
      if !@draining && @streams.empty?
        remaining = @server.idle_timeout - (now - @activity)
        if remaining <= Time::Span.zero
          @server.record_idle_timeout
          drain
        else
          wait = Math.min(wait, remaining)
        end
      end
      @streams.each_value do |stream|
        next if stream.dispatch_state.rejected?
        remaining = @server.stream_timeout - (now - stream.progress)
        if remaining <= Time::Span.zero
          stream.reject
          @server.record_stream_timeout
          reset(stream.id, LibKemalH2::CANCEL)
        else
          wait = Math.min(wait, remaining)
        end
      end
      flush
      now + Math.max(1.second, wait)
    end

    # After both GOAWAYs, libnghttp2 no longer wants input. Let the reader
    # collect in-flight TLS records so closing with unread bytes doesn't
    # turn a successful drain into a TCP reset. Never extend server shutdown.
    private def finish_peer_drain
      deadline = Kemal::HTTP2.now + 100.milliseconds
      loop do
        remaining = deadline - Kemal::HTTP2.now
        break if remaining <= Time::Span.zero
        select
        when @stop.receive?
          break
        when event = @events.receive
          break if event.is_a?(SocketEOF)
          receive_input(event) { } if event.is_a?(SocketInput)
        when timeout(remaining)
          break
        end
      end
    rescue IO::EOFError
      # The peer completed its TLS shutdown.
    end
  end
end
