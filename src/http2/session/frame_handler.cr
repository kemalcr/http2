module Kemal::HTTP2
  # Process frame boundaries and native frame notifications on the session fiber.
  class Session
    private def identifier(bytes)
      (IO::ByteFormat::BigEndian.decode(UInt32, bytes) & 0x7fff_ffff_u32).to_i
    end

    # Leave preface and continuation ordering to libnghttp2. Only consume a
    # complete control frame locally when a stream reset replaces it.
    private def handled_control?(bytes, payload_size) : Bool
      kind = bytes[3]
      sequenced = @sequenced
      header = kind.in?(LibKemalH2::HEADERS, LibKemalH2::CONTINUATION)
      @sequenced = header && !bytes[4].bits_set?(LibKemalH2::END_HEADERS)
      # The native frame callback waits for a complete DATA frame or
      # header block. Track the stream across intermediate TLS reads.
      id = identifier(bytes + 5)
      @fragment_id = if @sequenced || (@input.fragmented? && (header || kind == LibKemalH2::DATA))
                       id
                     end
      @header_since ||= Kemal::HTTP2.now if @sequenced || (header && @input.fragmented?)
      return false if sequenced

      case kind
      when LibKemalH2::WINDOW_UPDATE
        # libnghttp2 can escalate a stream overflow to a connection error.
        # Keep unrelated streams alive by applying §6.9.1 before submission.
        if payload_size == 4 && @streams.has_key?(id)
          increment = identifier(bytes + 9)
          if LibKemalH2.remote_window(@native, id) > Int32::MAX - increment
            reset(id, LibKemalH2::FLOW_CONTROL_ERROR)
            return true
          end
        end
      when LibKemalH2::PRIORITY
        if payload_size == 5 && (id.zero? || identifier(bytes + 9) == id)
          if @streams.has_key?(id)
            reset(id, LibKemalH2::PROTOCOL_ERROR)
            return true
          end
          check LibKemalH2.terminate(@native, LibKemalH2::PROTOCOL_ERROR)
        end
      when LibKemalH2::HEADERS, LibKemalH2::DATA
        # A trailer may race an outbound reset (§5.1). Defer uncertain IDs
        # to the library without keeping an unbounded set of past streams.
        if id <= @last_id && id > @last_reset_id && !@streams.has_key?(id)
          code = kind == LibKemalH2::DATA || id == @last_id ? LibKemalH2::STREAM_CLOSED : LibKemalH2::PROTOCOL_ERROR
          check LibKemalH2.terminate(@native, code)
        end
      end
      false
    end

    def frame(frame)
      if frame.kind == LibKemalH2::GOAWAY
        @peer_goaway = true
        drain
        return
      end
      return unless frame.kind.in?(LibKemalH2::HEADERS, LibKemalH2::DATA)
      return unless stream = @streams[frame.id]?
      return if stream.dispatch_state.rejected?
      stream.progress = Kemal::HTTP2.now
      stream.finish_input if frame.flags.bits_set?(LibKemalH2::END_STREAM)
      admit_request(stream) if stream.dispatch_state.pending?
    end

    def data(id, bytes)
      check LibKemalH2.consume_connection(@native, bytes.size)
      @streams[id]?.try &.input.try &.push(bytes)
    end

    def sent(frame)
      if frame.kind == LibKemalH2::RST_STREAM
        @last_reset_id = Math.max(@last_reset_id, frame.id)
        return
      end
      return unless frame.kind.in?(LibKemalH2::HEADERS, LibKemalH2::DATA)
      return unless frame.flags.bits_set?(LibKemalH2::END_STREAM)
      # An early response can finish before its upload (RFC 9113 §8.1).
      if (stream = @streams[frame.id]?) && !stream.received_end && !stream.keep_input?
        reset(frame.id, LibKemalH2::NO_ERROR)
      end
    end

    def closed(id, code)
      if stream = @streams.delete(id)
        @server.record_stream_close(code)
        stream.done(code)
        if stream.dispatched?
          @check_handler_backlog = true
          record_fault if fault?(code)
        end
      end
      @activity = Kemal::HTTP2.now
    end
  end
end
