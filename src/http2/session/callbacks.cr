module Kemal::HTTP2
  # Own the C callback boundary, including exception translation.
  class Session
    private def check(value)
      if error = @fatal
        raise error
      end
      raise IO::Error.new(String.new(LibKemalH2.strerror(value.to_i))) if value < 0
    end

    # Exceptions must not cross the C callback boundary.
    def callback(&) : Int32
      yield
      0
    rescue ex
      callback_failure(ex)
    end

    private def callback_failure(ex)
      @fatal = ex
      LibKemalH2::CALLBACK_ERROR
    end

    def self.read_callback(session : Void*, id : Int32, buffer : UInt8*, size : LibC::SizeT,
                           flags : UInt32*, source : Void*, user : Void*) : LibC::SSizeT
      owner = Box(Session).unbox(user)
      owner.provide(id, buffer, size, flags)
    end

    def provide(id, buffer, size, flags)
      @streams[id].provide(buffer, size, flags)
    rescue ex
      @fatal = ex
      LibC::SSizeT.new(LibKemalH2::CALLBACK_ERROR)
    end

    private def setup
      cb = Pointer(Void).null
      opt = Pointer(Void).null
      begin
        check LibKemalH2.callbacks_new(pointerof(cb))
        check LibKemalH2.options_new(pointerof(opt))
        LibKemalH2.manual_flow(opt, 1)
        LibKemalH2.on_header(cb, ->(_s, frame, name, n, value, v, _flags, user) {
          owner = Box(Session).unbox(user)
          owner.header(frame.value.id, name, n, value, v)
        })
        LibKemalH2.on_frame(cb, ->(_s, frame, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.frame(frame.value) }
        })
        LibKemalH2.on_sent(cb, ->(_s, frame, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.sent(frame.value) }
        })
        LibKemalH2.on_data(cb, ->(_s, _flags, id, data, n, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.data(id, Bytes.new(data, n.to_i)) }
        })
        LibKemalH2.on_close(cb, ->(_s, id, code, user) {
          owner = Box(Session).unbox(user)
          owner.callback { owner.closed(id, code) }
        })
        check LibKemalH2.server_new(pointerof(@native), cb, Box.box(self), opt)
        settings = [
          LibKemalH2::Setting.new(id: 3, value: @server.max_streams.to_u32),
          LibKemalH2::Setting.new(id: 6, value: @server.max_headers_size.to_u32),
        ]
        check LibKemalH2.settings(@native, 0, settings.to_unsafe, settings.size)
      ensure
        LibKemalH2.callbacks_free(cb) unless cb.null?
        LibKemalH2.options_free(opt) unless opt.null?
      end
    end

    def header(id, name, n, value, v) : Int32
      stream = @streams[id] ||= Stream.new(id, @events)
      stream.receive_header(Bytes.new(name, n.to_i), Bytes.new(value, v.to_i), @server.max_headers_size) do |code|
        reset(id, code)
        # An oversized header list closes with CANCEL, like a timeout.
        record_fault if stream.dispatched?
      end
    rescue ex
      callback_failure(ex)
    end
  end
end
