require "net/http"

module Events
  # One signed POST of an event to a patch app's endpoint.
  #
  # Patch apps are on the private network, which NetworkGuard refuses. This is the one place in
  # Stash that connects there on purpose, so it is narrow:
  #
  #   - The URL comes from an Events::Endpoint, that is, from the environment. No URL from a
  #     request, a database row or archived content reaches this class.
  #   - The address must be public or in PRIVATE_NETWORKS. Loopback, link-local, the
  #     cloud metadata services and the other special ranges stay refused.
  #   - The connection goes to the address that was checked, never through a proxy, and a
  #     redirect is not followed.
  #   - Plain http is for the private network only.
  #   - Only the status code of the answer is read.
  module Sender
    # The endpoint has an address that no patch app can have, or is public without https.
    class Refused < StandardError; end

    # RFC 1918, the tailnet (CGNAT) and the IPv6 unique local addresses.
    PRIVATE_NETWORKS = %w[10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 fc00::/7]
      .map { |range| IPAddr.new(range) }.freeze
    # Cloud metadata services inside those ranges: AWS and Google over IPv6, and Alibaba.
    METADATA = %w[fd00:ec2::254 fd20:ce::254 100.100.100.200].map { |ip| IPAddr.new(ip) }.freeze
    # Of the whole call: DNS, connect, TLS, the request and the status line.
    TIMEOUT = 10
    CONNECT_TIMEOUT = 3

    # Returns the status code. Raises Refused, or a network error.
    def self.post(endpoint, delivery)
      uri = URI.parse(endpoint.url)
      Timeout.timeout(TIMEOUT) do
        start(uri) do |http|
          # `break` leaves before the body is read.
          http.request(request_for(uri, endpoint, delivery)) { |response| break response.code.to_i }
        end
      end
    end

    def self.request_for(uri, endpoint, delivery)
      timestamp = Time.current.to_i.to_s
      request = Net::HTTP::Post.new(uri.request_uri)
      request["Content-Type"] = "application/json"
      request["User-Agent"] = "Stash-Events/1.0"
      request["X-Stash-Event"] = delivery.event
      request["X-Stash-Event-Id"] = delivery.public_id
      request["X-Stash-Timestamp"] = timestamp
      request["X-Stash-Signature"] = endpoint.sign(timestamp, delivery.body)
      request.body = delivery.body
      request
    end
    private_class_method :request_for

    # Tries the addresses in order: a tailnet name has an IPv6 address that a container without
    # IPv6 cannot reach.
    def self.start(uri)
      addresses = addresses_for!(uri)
      addresses.each_with_index do |address, index|
        # The nil is the proxy: without it Net::HTTP reads http_proxy from the environment.
        http = Net::HTTP.new(uri.hostname, uri.port, nil)
        http.ipaddr = address
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = CONNECT_TIMEOUT
        http.read_timeout = TIMEOUT
        http.max_retries = 0
        begin
          http.start
        rescue SystemCallError, Net::OpenTimeout
          raise if index == addresses.size - 1

          next
        end
        begin
          return yield(http)
        ensure
          http.finish if http.started?
        end
      end
    end
    private_class_method :start

    def self.addresses_for!(uri)
      addresses = NetworkGuard.addresses(uri.hostname)
      raise SocketError, "#{uri.hostname} has no address" if addresses.empty?

      addresses.each do |address|
        next if private_network?(address)

        raise Refused, "the endpoint resolves to #{address}, which is not an address of a patch app" unless NetworkGuard.public_address?(address)
        raise Refused, "the endpoint is public, so it needs https" unless uri.scheme == "https"
      end
    end
    private_class_method :addresses_for!

    def self.private_network?(address)
      ip = IPAddr.new(address)
      METADATA.exclude?(ip) && PRIVATE_NETWORKS.any? { |range| range.family == ip.family && range.include?(ip) }
    end
    private_class_method :private_network?
  end
end
