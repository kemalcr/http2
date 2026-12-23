module Kemal::HTTP2
  # Identify frame boundaries in decrypted TLS chunks. The native parser
  # receives payloads directly. Only a fragmented header or a short control
  # frame prefix needs storage, independent of the advertised payload length.
  class FrameInput
    private HEADER = 9
    private PREFIX = HEADER + 5
    @partial = Bytes.new(PREFIX)
    @used = 0
    @remaining = 24 # Client connection preface, validated by libnghttp2.

    # While yielding the start of a frame, will more payload follow?
    def fragmented? : Bool
      @remaining > 0
    end

    # Yield a borrowed slice and the declared payload length when the
    # slice starts with a header (nil on the preface and payload fragments).
    # A correctly sized PRIORITY or WINDOW_UPDATE always fits in that slice.
    def feed(bytes : Bytes, &)
      until bytes.empty?
        if @remaining > 0
          n = Math.min(bytes.size, @remaining)
          @remaining -= n
          yield bytes[0, n], nil
          bytes += n
          next
        end

        # Common case: no copy and only one native call for a complete frame.
        if @used.zero? && bytes.size >= HEADER && bytes.size >= prefix_size(bytes)
          total = HEADER + length(bytes)
          n = Math.min(bytes.size, total)
          @remaining = total - n
          yield bytes[0, n], total - HEADER
          bytes += n
          next
        end

        target = @used < HEADER ? HEADER : prefix_size(@partial)
        n = Math.min(bytes.size, target - @used)
        bytes[0, n].copy_to(@partial + @used)
        @used += n
        bytes += n
        if @used >= HEADER && @used == prefix_size(@partial)
          payload_size = length(@partial)
          @remaining = HEADER + payload_size - @used
          prefix = @partial[0, @used]
          @used = 0
          yield prefix, payload_size
        end
      end
    end

    private def length(bytes)
      (IO::ByteFormat::BigEndian.decode(UInt32, bytes) >> 8).to_i
    end

    private def prefix_size(bytes)
      case bytes[3]
      when LibKemalH2::PRIORITY
        return HEADER + 5 if length(bytes) == 5
      when LibKemalH2::WINDOW_UPDATE
        return HEADER + 4 if length(bytes) == 4
      end
      HEADER
    end
  end
end
