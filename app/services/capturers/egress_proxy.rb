require "socket"

module Capturers
  # A small HTTP proxy inside the worker process, on 127.0.0.1, that the capture tools use for
  # every connection: git, yt-dlp, gallery-dl and Chromium. For each request it resolves the
  # host, refuses a private or internal address (NetworkGuard), and connects to the address it
  # checked. A redirect or a link to another host goes through the same check, because the tool
  # makes a new request to the proxy for it.
  #
  # It speaks the two proxy forms the tools use:
  #   CONNECT host:port          a tunnel, for https and WebSockets. Bytes pass through as they
  #                              are; the proxy never sees inside TLS.
  #   GET http://host/path       plain http. The proxy sends the request on in origin form with
  #                              "Connection: close", so one upstream connection serves one host.
  # A refused host gets "403 Forbidden" with the reason in the body.
  #
  # One proxy runs per process. It starts on first use and starts again after a fork.
  class EgressProxy
    CONNECT_TIMEOUT = 15
    HEADER_TIMEOUT = 30
    MAX_HEADER_BYTES = 64.kilobytes
    # Hop-by-hop and proxy headers that must not reach the origin.
    DROPPED_HEADERS = %w[proxy-connection proxy-authorization connection keep-alive].freeze

    @mutex = Mutex.new

    class << self
      # "http://127.0.0.1:<port>", the URL a tool gets as its proxy. Starts the proxy if needed.
      def url
        "http://127.0.0.1:#{instance.port}"
      end

      # The proxy variables for a tool's environment. curl (git) reads the lowercase names and
      # Python and Go read both.
      def env
        proxy = url
        {
          "http_proxy" => proxy, "https_proxy" => proxy, "HTTP_PROXY" => proxy, "HTTPS_PROXY" => proxy,
          "all_proxy" => proxy, "ALL_PROXY" => proxy, "no_proxy" => "", "NO_PROXY" => ""
        }
      end

      def instance
        @mutex.synchronize do
          @instance = nil unless @instance&.alive?
          @instance ||= new.tap(&:start)
        end
      end
    end

    attr_reader :port

    def initialize
      @pid = Process.pid
    end

    def start
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @thread = Thread.new { accept_loop }
      @thread.name = "stash-egress-proxy"
      self
    end

    def alive?
      @pid == Process.pid && @thread&.alive?
    end

    def stop
      @server&.close
      @thread&.join(1)
    end

    private

    def accept_loop
      loop do
        client = @server.accept
        Thread.new(client) { |socket| serve(socket) }
      end
    rescue IOError, Errno::EBADF
      nil
    end

    def serve(client)
      request_line, headers = read_head(client)
      return unless request_line

      method, target, version = request_line.split(" ", 3)
      if method == "CONNECT"
        host, port = split_host_port(target, 443)
        upstream = open_upstream(client, host, port) or return
        client.write("HTTP/1.1 200 Connection Established\r\n\r\n")
        pipe(client, upstream)
      else
        uri = URI.parse(target.to_s)
        return refuse(client, 400, "only absolute http URLs") unless uri.is_a?(URI::HTTP) && uri.host.present?

        upstream = open_upstream(client, uri.host, uri.port) or return
        upstream.write(forward_head(method, uri, version, headers))
        pipe(client, upstream)
      end
    rescue URI::InvalidURIError
      refuse(client, 400, "a malformed URL")
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    ensure
      client.close unless client.closed?
    end

    # The request line and the header lines, or nil when the client sent nothing useful.
    # It reads one byte at a time, so nothing after the head (a request body, the TLS hello)
    # is taken from the socket before the pipe starts.
    def read_head(client)
      head = +""
      client.timeout = HEADER_TIMEOUT
      until head.end_with?("\r\n\r\n")
        head << client.readpartial(1)
        if head.bytesize > MAX_HEADER_BYTES
          refuse(client, 431, "the request head is too large")
          return nil
        end
      end
      client.timeout = nil
      lines = head.split("\r\n")
      [ lines.first, lines.drop(1) ]
    rescue EOFError, IO::TimeoutError
      nil
    end

    # A socket to the checked address of `host`, or nil after a refusal was sent to the client.
    def open_upstream(client, host, port)
      address = NetworkGuard.address_for!(host)
      Socket.tcp(address, port, connect_timeout: CONNECT_TIMEOUT)
    rescue NetworkGuard::PrivateAddress => e
      Rails.logger.warn("egress proxy refused #{host}:#{port}: #{e.message}")
      refuse(client, 403, e.message)
      nil
    rescue SocketError, SystemCallError, IO::TimeoutError => e
      refuse(client, 502, "could not reach #{host}: #{e.class}")
      nil
    end

    def forward_head(method, uri, version, headers)
      kept = headers.reject { |line| DROPPED_HEADERS.include?(line.split(":", 2).first.to_s.strip.downcase) }
      [ "#{method} #{uri.request_uri} #{version}", *kept, "Connection: close", "", "" ].join("\r\n")
    end

    def split_host_port(target, default_port)
      match = target.to_s.match(/\A\[?([^\]]+?)\]?(?::(\d+))?\z/)
      [ match && match[1], match && match[2] ? match[2].to_i : default_port ]
    end

    # Copies bytes both ways until either side closes.
    def pipe(client, upstream)
      upward = Thread.new do
        IO.copy_stream(client, upstream)
      rescue IOError, SystemCallError
        nil
      ensure
        upstream.close_write rescue nil
      end
      begin
        IO.copy_stream(upstream, client)
      rescue IOError, SystemCallError
        nil
      end
      upward.kill
      upward.join(1)
    ensure
      upstream.close unless upstream.closed?
    end

    def refuse(client, status, reason)
      body = "Stash refused this request: #{reason}\n"
      client.write("HTTP/1.1 #{status} #{Rack::Utils::HTTP_STATUS_CODES[status]}\r\nContent-Type: text/plain\r\n" \
                   "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      true
    rescue IOError, SystemCallError
      true
    end
  end
end
