module Kemal::HTTP2
  class Session
    private def queue_output(event : Output)
      return unless stream = @streams[event.id]?
      if fields = event.fields
        stream.progress = Kemal::HTTP2.now
        respond(Headers.new(event.id, fields, false))
      end
      # With no credit nghttp2 won't poll the DATA provider, even for
      # an empty EOF. All prior writes were acknowledged, so an empty
      # trailing HEADERS block can end the stream without a window update.
      if event.final && event.bytes.empty? &&
         (LibKemalH2.remote_window(@native, event.id) == 0 || LibKemalH2.connection_window(@native) == 0)
        check LibKemalH2.submit_headers(@native, LibKemalH2::END_STREAM, event.id, nil, nil, 0, nil)
        return
      end
      stream.queue_output(event) { check LibKemalH2.resume(@native, event.id) }
    end

    private def respond(event : Headers)
      # Direct replies (e.g. 417) bypass Kemal's Date middleware and
      # respond_with_status clears its headers. Preserve an existing date.
      unless event.interim || event.fields.any? { |name, _| name == "date" }
        event.fields << {"date", HTTP.format_time(Time.utc)}
      end
      # Both submission APIs copy the fields before returning. Keep common
      # blocks on the stack and size larger ones by the actual field count.
      local = uninitialized LibKemalH2::Field[8]
      count = event.fields.size
      fields = count <= local.size ? local.to_slice[0, count] : Slice.new(count, LibKemalH2::Field.new)
      event.fields.each_with_index do |(name, value), i|
        fields[i] = LibKemalH2::Field.new(name: name.to_unsafe, namelen: name.bytesize,
          value: value.to_unsafe, valuelen: value.bytesize,
          flags: (name == "set-cookie" ? 1_u8 : 0_u8))
      end
      # An informational HEADERS block has no DATA provider and must leave
      # the stream available for further hints and the final response.
      if event.interim
        check LibKemalH2.submit_headers(@native, 0, event.id, nil, fields.to_unsafe, fields.size, nil)
        return
      end
      provider = LibKemalH2::Provider.new(read: ->Session.read_callback(Void*, Int32, UInt8*, LibC::SizeT, UInt32*, Void*, Void*))
      check LibKemalH2.respond(@native, event.id, fields.to_unsafe, fields.size,
        event.final ? Pointer(LibKemalH2::Provider).null : pointerof(provider))
    end

    private def flush
      write_frames
      @socket.flush
    end

    private def write_frames
      loop do
        count = LibKemalH2.send(@native, out bytes)
        check(count)
        break if count == 0
        @socket.write(Bytes.new(bytes, count.to_i))
      end
    end

    private def reset(id, code)
      check LibKemalH2.reset(@native, 0, id, code)
      @server.record_refusal if code == LibKemalH2::REFUSED_STREAM
    end
  end
end
