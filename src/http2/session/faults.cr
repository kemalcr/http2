module Kemal::HTTP2
  # libnghttp2 limits how many streams a peer may reset. A peer can also
  # provoke the server into resetting them, which frees stream slots just as
  # quickly while the handlers keep running (CVE-2025-8671). Give these
  # resets the same budget, whichever layer detects the fault. A request
  # rejected before dispatch leaves no work behind. Counting it would let one
  # user of a shared proxy connection end the streams of all others.
  class Session
    private FAULT_BURST = 1000.0
    private FAULT_RATE  =   33.0 # Restored per second

    @fault_budget = FAULT_BURST
    @fault_time = Kemal::HTTP2.now
    @fault_limited = false

    private def record_fault
      return if @fault_limited
      now = Kemal::HTTP2.now
      restored = (now - @fault_time).total_seconds * FAULT_RATE
      @fault_budget = Math.min(@fault_budget + restored, FAULT_BURST) - 1
      @fault_time = now
      return if @fault_budget >= 0
      @fault_limited = true
      @server.record_fault_limit
      check LibKemalH2.terminate(@native, LibKemalH2::ENHANCE_YOUR_CALM)
    end

    # Refusals, timeouts and application failures are not the peer's fault.
    private def fault?(code) : Bool
      code.in?(LibKemalH2::PROTOCOL_ERROR, LibKemalH2::FLOW_CONTROL_ERROR,
        LibKemalH2::STREAM_CLOSED, LibKemalH2::FRAME_SIZE_ERROR)
    end
  end
end
