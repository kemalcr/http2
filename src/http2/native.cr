# Bind the original libnghttp2 1.x ABI, also available on distributions
# predating the *2 (nghttp2_ssize) variants of these functions.
@[Link("nghttp2", pkg_config: "libnghttp2")]
lib LibKemalH2
  alias Size = LibC::SizeT
  alias Count = LibC::SSizeT
  alias Session = Void*
  alias Callbacks = Void*
  alias Options = Void*

  # Every nghttp2_frame union member starts with nghttp2_frame_hd.
  struct Frame
    length : Size
    id : Int32
    kind : UInt8
    flags : UInt8
    reserved : UInt8
  end

  struct Field
    name : UInt8*
    value : UInt8*
    namelen : Size
    valuelen : Size
    flags : UInt8
  end

  struct Setting
    id : Int32
    value : UInt32
  end

  alias Read = (Session, Int32, UInt8*, Size, UInt32*, Void*, Void*) -> Count

  struct Provider
    source : Void*
    read : Read
  end

  alias Header = (Session, Frame*, UInt8*, Size, UInt8*, Size, UInt8, Void*) -> Int32
  alias FrameEvent = (Session, Frame*, Void*) -> Int32
  alias Data = (Session, UInt8, Int32, UInt8*, Size, Void*) -> Int32
  alias Closed = (Session, Int32, UInt32, Void*) -> Int32

  fun callbacks_new = nghttp2_session_callbacks_new(Callbacks*) : Int32
  fun callbacks_free = nghttp2_session_callbacks_del(Callbacks)
  fun on_header = nghttp2_session_callbacks_set_on_header_callback(Callbacks, Header)
  fun on_frame = nghttp2_session_callbacks_set_on_frame_recv_callback(Callbacks, FrameEvent)
  fun on_sent = nghttp2_session_callbacks_set_on_frame_send_callback(Callbacks, FrameEvent)
  fun on_data = nghttp2_session_callbacks_set_on_data_chunk_recv_callback(Callbacks, Data)
  fun on_close = nghttp2_session_callbacks_set_on_stream_close_callback(Callbacks, Closed)
  fun options_new = nghttp2_option_new(Options*) : Int32
  fun options_free = nghttp2_option_del(Options)
  fun manual_flow = nghttp2_option_set_no_auto_window_update(Options, Int32)
  fun server_new = nghttp2_session_server_new2(Session*, Callbacks, Void*, Options) : Int32
  fun free = nghttp2_session_del(Session)
  fun settings = nghttp2_submit_settings(Session, UInt8, Setting*, Size) : Int32
  fun receive = nghttp2_session_mem_recv(Session, UInt8*, Size) : Count
  fun send = nghttp2_session_mem_send(Session, UInt8**) : Count
  fun want_read = nghttp2_session_want_read(Session) : Int32
  fun want_write = nghttp2_session_want_write(Session) : Int32
  fun remote_window = nghttp2_session_get_stream_remote_window_size(Session, Int32) : Int32
  fun connection_window = nghttp2_session_get_remote_window_size(Session) : Int32
  fun set_local_window_size = nghttp2_session_set_local_window_size(Session, UInt8, Int32, Int32) : Int32
  fun consume_connection = nghttp2_session_consume_connection(Session, Size) : Int32
  fun consume_stream = nghttp2_session_consume_stream(Session, Int32, Size) : Int32
  fun submit_headers = nghttp2_submit_headers(Session, UInt8, Int32, Void*, Field*, Size, Void*) : Int32
  fun respond = nghttp2_submit_response(Session, Int32, Field*, Size, Provider*) : Int32
  fun resume = nghttp2_session_resume_data(Session, Int32) : Int32
  fun reset = nghttp2_submit_rst_stream(Session, UInt8, Int32, UInt32) : Int32
  fun terminate = nghttp2_session_terminate_session(Session, UInt32) : Int32
  fun goaway = nghttp2_submit_goaway(Session, UInt8, Int32, UInt32, UInt8*, Size) : Int32
  fun strerror = nghttp2_strerror(Int32) : UInt8*

  TEMPORAL_CALLBACK_FAILURE = -521

  DEFERRED           =  -508
  CALLBACK_ERROR     =  -902
  END_STREAM         =  1_u8
  EOF                = 1_u32
  DATA               =  0_u8
  CONTINUATION       =  9_u8
  END_HEADERS        =  4_u8
  HEADERS            =  1_u8
  PRIORITY           =  2_u8
  RST_STREAM         =  3_u8
  GOAWAY             =  7_u8
  WINDOW_UPDATE      =  8_u8
  NO_ERROR           = 0_u32
  PROTOCOL_ERROR     = 1_u32
  FLOW_CONTROL_ERROR = 3_u32
  STREAM_CLOSED      = 5_u32
  INTERNAL_ERROR     = 2_u32
  REFUSED_STREAM     = 7_u32
  CANCEL             = 8_u32

  FRAME_SIZE_ERROR  =  6_u32
  ENHANCE_YOUR_CALM = 11_u32
end
