module Kemal::HTTP2
  # The reader transfers the whole mutable buffer to the session fiber.
  # Only the first size bytes contain ciphertext.
  record SocketInput, buffer : Bytes, size : Int32

  # Socket EOF is distinct from a closed and empty event channel.
  struct SocketEOF
  end

  # An Output slice is borrowed until acknowledged.
  record Headers, id : Int32, fields : Array(Tuple(String, String)), final : Bool, interim : Bool = false
  record Output, id : Int32, bytes : Bytes, final : Bool
  record Consumed, id : Int32, size : Int32
  record Reset, id : Int32, code : UInt32 = LibKemalH2::INTERNAL_ERROR
  alias Event = SocketInput | Headers | Output | Consumed | Reset | SocketEOF
end
