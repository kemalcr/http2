module Kemal::HTTP2
  # :nodoc:
  # Raised in a handler whose stream has ended. Kemal logs the exception, and
  # a peer can cancel streams cheaply. A backtrace would point to no fault and
  # let the peer write about 2 KB of log for each request of 90 bytes.
  class StreamClosed < IO::Error
    def backtrace? : Array(String)?
    end
  end

  # The reader transfers the whole mutable buffer to the session fiber.
  # Only the first size bytes contain ciphertext.
  record SocketInput, buffer : Bytes, size : Int32

  # Socket EOF is distinct from a closed and empty event channel.
  struct SocketEOF
  end

  record Headers, id : Int32, fields : Array(Tuple(String, String)), final : Bool, interim : Bool = false

  # A buffered close transfers its private field array to the session.
  # The DATA slice is only borrowed until the writer is acknowledged.
  record Output, id : Int32, bytes : Bytes, final : Bool, fields : Array(Tuple(String, String))? = nil
  record Consumed, id : Int32, size : Int32
  record Reset, id : Int32, code : UInt32 = LibKemalH2::INTERNAL_ERROR
  alias Event = SocketInput | Headers | Output | Consumed | Reset | SocketEOF
end
