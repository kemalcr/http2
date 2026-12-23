module Kemal::HTTP2
  # A few cheap connections must not fill the whole listener. Track what each
  # remote address holds across both protocols, for as long as it holds it.
  class Server < HTTP::Server
    # :nodoc:
    class Client
      getter key : String
      property connections = 0
      property handlers = 0

      def initialize(@key)
      end
    end

    @clients = {} of String => Client

    # :nodoc:
    # Leave a quarter of the listener to other addresses by default.
    def self.client_share(limit : Int32?) : Int32?
      limit && limit - limit // 4
    end

    # :nodoc:
    # One connection can always use every stream it was offered.
    def self.client_share(limit : Int32?, streams : Int32) : Int32?
      client_share(limit).try { |share| Math.max(share, streams) }
    end

    # :nodoc:
    # One IPv6 subscriber usually controls a whole /64. An IPv4 client keeps
    # its own address on a dual-stack listener.
    def self.client_key(address : String) : String
      return address unless address.includes?(':')
      return address unless fields = Socket::IPAddress.parse_v6_fields?(address)
      if fields[5] == 0xffff && (0..4).all? { |i| fields[i].zero? }
        return {fields[6] >> 8, fields[6] & 0xff, fields[7] >> 8, fields[7] & 0xff}.join('.')
      end
      "#{fields[0].to_s(16)}:#{fields[1].to_s(16)}:#{fields[2].to_s(16)}:#{fields[3].to_s(16)}::/64"
    end

    # Unix sockets have no address to tell clients apart.
    private def client_key(io) : String?
      return unless @max_client_connections || @max_client_handlers
      return unless socket = io.as?(IPSocket)
      Server.client_key(socket.remote_address.address)
    rescue
      # Usually the peer has already disconnected. This runs on the fiber that
      # accepts connections, so an escaped exception would stop the listener.
    end

    # Caller holds @guard. Returns false when the address is at its limit.
    private def admit_client?(key : String) : Bool
      client = @clients[key] ||= Client.new(key)
      limit = @max_client_connections
      # A new entry always fits, so a refusal never leaves an empty one.
      return false if limit && client.connections >= limit
      client.connections += 1
      true
    end

    # Caller holds @guard. Handlers can outlive the connection.
    private def forget_client(client)
      @clients.delete(client.key) if client.connections.zero? && client.handlers.zero?
    end
  end
end
