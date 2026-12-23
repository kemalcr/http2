module Kemal::HTTP2
  # Per-listener gauges and cumulative counters. The closure histogram is
  # copied on read and has a fixed set of keys, independent of peer input.
  record Stats,
    active_connections : Int32,
    pending_handshakes : Int32,
    active_sessions : Int32,
    active_handlers : Int32,
    completed_requests : Int64,
    rejected_connections : Int64,
    rejected_http1_requests : Int64,
    refused_streams : Int64,
    handshake_failures : Int64,
    idle_timeouts : Int64,
    stream_timeouts : Int64,
    header_timeouts : Int64,
    fault_limits : Int64,
    stream_closures : Hash(Symbol, Int64)

  class Server < HTTP::Server
    @completed_requests = 0_i64
    @rejected_connections = 0_i64
    @rejected_http1_requests = 0_i64
    @refused_streams = 0_i64
    @handshake_failures = 0_i64
    @idle_timeouts = 0_i64
    @stream_timeouts = 0_i64
    @header_timeouts = 0_i64
    @fault_limits = 0_i64
    @stream_closures = Hash(Symbol, Int64).new(0_i64)

    # Take a consistent snapshot using the same lock as admission and release.
    def stats : Stats
      @guard.synchronize do
        Stats.new(@connections, @handshakes.size, @sessions.size, @handlers,
          @completed_requests, @rejected_connections, @rejected_http1_requests,
          @refused_streams, @handshake_failures, @idle_timeouts, @stream_timeouts,
          @header_timeouts, @fault_limits, @stream_closures.dup)
      end
    end

    # :nodoc:
    def record_refusal : Nil
      @guard.synchronize { @refused_streams += 1 }
    end

    # :nodoc:
    def record_idle_timeout : Nil
      @guard.synchronize { @idle_timeouts += 1 }
    end

    # :nodoc:
    def record_stream_timeout : Nil
      @guard.synchronize { @stream_timeouts += 1 }
    end

    # :nodoc:
    def record_header_timeout : Nil
      @guard.synchronize { @header_timeouts += 1 }
    end

    # :nodoc:
    def record_fault_limit : Nil
      @guard.synchronize { @fault_limits += 1 }
    end

    # :nodoc:
    def record_stream_close(code : UInt32?) : Nil
      reason = case code
               when nil                            then :disconnected
               when LibKemalH2::NO_ERROR           then :no_error
               when LibKemalH2::REFUSED_STREAM     then :refused
               when LibKemalH2::CANCEL             then :cancelled
               when LibKemalH2::PROTOCOL_ERROR     then :protocol_error
               when LibKemalH2::FLOW_CONTROL_ERROR then :flow_control_error
               when LibKemalH2::INTERNAL_ERROR     then :internal_error
               else                                     :other
               end
      @guard.synchronize { @stream_closures[reason] += 1 }
    end
  end
end
