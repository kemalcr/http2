module Kemal::HTTP2
  # Socket timeouts restart with every byte received. Also bound the total
  # time a peer can hold a connection slot before it completes a request.
  class Server < HTTP::Server
    @watching = false

    # Caller holds @guard. One fiber covers every connection and exits
    # after the last one closes.
    private def watch_deadlines
      return if @watching
      @watching = true
      spawn enforce_deadlines
    end

    private def enforce_deadlines
      interval = {1.second, @handshake_timeout, @headers_timeout}.min
      loop do
        sleep interval
        expired = @guard.synchronize do
          if @connections.zero?
            @watching = false
            return
          end
          expired_sockets(Kemal::HTTP2.now)
        end
        # Closing the raw socket wakes the connection fiber, which alone
        # owns the TLS object and releases the slot.
        expired.each { |raw| disconnect(raw) }
      end
    end

    # Caller holds @guard.
    private def expired_sockets(now)
      expired = [] of IO
      @handshakes.each do |raw, since|
        expired << raw if now - since >= @handshake_timeout
      end
      # The idle wait before the first byte of a request is legitimate.
      # Without a limit on that wait, it can't be told apart from a slow head.
      return expired unless idle = @fallback_timeout
      @fallback.each_value do |client|
        next if client.busy || client.expired || now - client.waiting_since < idle + @headers_timeout
        client.expired = true
        @header_timeouts += 1
        expired << client.raw
      end
      expired
    end
  end
end
