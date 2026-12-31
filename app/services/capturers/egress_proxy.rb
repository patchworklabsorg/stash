require "socket"

module Capturers
  # A small HTTP proxy inside the worker process, on 127.0.0.1, that the capture tools use for
  # every connection: git, yt-dlp, gallery-dl, ffmpeg, LibreOffice and Chromium. For each request
  # it resolves the host, refuses a private or internal address (NetworkGuard), and connects to
  # an address it checked. A redirect or a link to another host goes through the same check,
  # because the tool makes a new request to the proxy for it.
  #
  # It speaks the two proxy forms the tools use:
  #   CONNECT host:port          a tunnel, for https and WebSockets. Bytes pass through as they
  #                              are; the proxy never sees inside TLS.
  #   GET http://host/path       plain http. The proxy sends the request on in origin form with
  #                              "Connection: close".
  # A refused host gets "403 Forbidden" with the reason in the body, and goes into #refusals.
  #
  # CaptureJob opens one proxy for each capture (EgressProxy.open), so the refusals belong to
  # that capture and its connections close with it. Code outside a capture gets a shared proxy.
  class EgressProxy
    CONNECT_TIMEOUT = 15
    # The whole request head must come within this many seconds.
    HEADER_TIMEOUT = 30
    # A connection with no bytes either way for this long is closed.
    IDLE_TIMEOUT = 120
    MAX_HEADER_BYTES = 64.kilobytes
    MAX_CONNECTIONS = 128
    CHUNK = 64.kilobytes
    # Hop-by-hop and proxy headers that must not reach the origin.
    DROPPED_HEADERS = %w[proxy-connection proxy-authorization connection keep-alive].freeze
    REFUSAL = "Stash refused this request".freeze
    # On the 403 for a private address, so Capturers::Page can tell it from a 403 of the site.
    REFUSED_HEADER = "X-Stash-Refused".freeze

    @mutex = Mutex.new

    class << self
      # Runs the block with a new proxy as the current one for this thread, then stops it.
      def open
        proxy = new.start
        previous = Thread.current[:stash_egress_proxy]
        Thread.current[:stash_egress_proxy] = proxy
        yield proxy
      ensure
        Thread.current[:stash_egress_proxy] = previous
        proxy&.stop
      end

      # The proxy of the capture that runs in this thread, or the shared one.
      def current
        Thread.current[:stash_egress_proxy] || shared
      end

      # "http://127.0.0.1:<port>", the URL a tool gets as its proxy.
      def url
        "http://127.0.0.1:#{current.port}"
      end

      # The proxy variables for a tool's environment. curl (git) reads the lowercase names, and
      # Python, Go and ffmpeg read one or both.
      def env
        proxy = url
        {
          "http_proxy" => proxy, "https_proxy" => proxy, "HTTP_PROXY" => proxy, "HTTPS_PROXY" => proxy,
          "all_proxy" => proxy, "ALL_PROXY" => proxy, "no_proxy" => "", "NO_PROXY" => ""
        }
      end

      def shared
        @mutex.synchronize do
          @shared = nil unless @shared&.alive?
          @shared ||= new.start
        end
      end
    end

    attr_reader :port

    def initialize(header_timeout: HEADER_TIMEOUT)
      @header_timeout = header_timeout
      @pid = Process.pid
      @refusals = []
      @sockets = []
      @lock = Mutex.new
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

    # Closes the server and every open connection.
    def stop
      @server&.close
      @lock.synchronize { @sockets.dup }.each { |socket| socket.close rescue nil }
      @thread&.join(1)
    end

    # The hosts it refused, each with the reason.
    def refusals
      @lock.synchronize { @refusals.dup }
    end

    private

    def accept_loop
      loop do
        client = @server.accept
        if @lock.synchronize { @sockets.size } >= MAX_CONNECTIONS * 2
          refuse(client, 503, "too many connections")
          client.close
          next
        end
        track(client)
        Thread.new(client) { |socket| serve(socket) }
      rescue Errno::EMFILE, Errno::ENFILE, Errno::ECONNABORTED, Errno::EPROTO
        sleep 0.1
      end
    rescue IOError, Errno::EBADF
      nil
    end

    def serve(client)
      head, rest = read_head(client)
      return unless head

      request_line, *headers = head.split("\r\n")
      method, target, version = request_line.to_s.split(" ", 3)
      if method == "CONNECT"
        host, port = split_host_port(target, 443)
        upstream = open_upstream(client, host, port) or return
        client.write("HTTP/1.1 200 Connection Established\r\n\r\n")
        upstream.write(rest) unless rest.empty?
      else
        uri = URI.parse(target.to_s)
        # An https URL here would go out as plain text to port 443. Clients use CONNECT for https.
        unless uri.instance_of?(URI::HTTP) && uri.host.present?
          return refuse(client, 400, "only absolute http URLs; use CONNECT for https")
        end

        upstream = open_upstream(client, uri.host, uri.port) or return
        upstream.write(forward_head(method, uri, version, headers) + rest)
      end
      pipe(client, upstream)
    rescue URI::InvalidURIError
      refuse(client, 400, "a malformed URL")
    rescue IOError, SystemCallError, IO::TimeoutError
      nil
    ensure
      untrack(client)
      client.close unless client.closed?
    end

    # The head of the request, without the blank line, and the bytes that came after it (a
    # request body, or a TLS hello that came early). nil when the client sent no full head in
    # time.
    def read_head(client)
      buffer = +"".b
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @header_timeout
      until (at = buffer.index("\r\n\r\n"))
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if left <= 0 || !client.wait_readable(left)

        buffer << client.readpartial(CHUNK)
        if buffer.bytesize > MAX_HEADER_BYTES
          refuse(client, 431, "the request head is too large")
          return nil
        end
      end
      [ buffer.byteslice(0, at), buffer.byteslice(at + 4, buffer.bytesize) ]
    rescue EOFError
      nil
    end

    # A socket to a checked address of `host`, or nil after a refusal was sent to the client.
    def open_upstream(client, host, port)
      addresses = NetworkGuard.addresses_for!(host)
      socket = connect_any(addresses, port)
      track(socket)
      socket
    rescue NetworkGuard::PrivateAddress => e
      @lock.synchronize { @refusals << "#{host}: #{e.message}" }
      Rails.logger.warn("egress proxy refused #{host}:#{port}: #{e.message}")
      refuse(client, 403, e.message)
      nil
    rescue SocketError, SystemCallError, IO::TimeoutError => e
      refuse(client, 502, "could not reach #{host}: #{e.class}")
      nil
    end

    def connect_any(addresses, port)
      addresses.each_with_index do |address, index|
        return Socket.tcp(address, port, connect_timeout: CONNECT_TIMEOUT)
      rescue SystemCallError, IO::TimeoutError
        raise if index == addresses.size - 1
      end
    end

    def forward_head(method, uri, version, headers)
      kept = headers.reject { |line| DROPPED_HEADERS.include?(line.split(":", 2).first.to_s.strip.downcase) }
      [ "#{method} #{uri.request_uri} #{version}", *kept, "Connection: close", "", "" ].join("\r\n")
    end

    def split_host_port(target, default_port)
      match = target.to_s.match(/\A\[?([^\]]+?)\]?(?::(\d+))?\z/)
      [ match && match[1], match && match[2] ? match[2].to_i : default_port ]
    end

    # Copies bytes both ways until both sides are done, or nothing moves for IDLE_TIMEOUT. A
    # side that ends its writing passes that on (close_write), so a request whose sender closed
    # its half still gets its answer. When the upstream ends, the connection is done. Then both
    # sides close, so no thread waits on a silent peer.
    def pipe(client, upstream)
      [ client, upstream ].each { |socket| socket.timeout = IDLE_TIMEOUT }
      open = [ client, upstream ]
      until open.empty?
        ready, = IO.select(open, nil, nil, IDLE_TIMEOUT)
        break unless ready

        ready.each do |from|
          to = from == client ? upstream : client
          data = from.read_nonblock(CHUNK, exception: false)
          next if data == :wait_readable

          if data.nil?
            return if from == upstream

            open.delete(from)
            to.close_write
          else
            to.write(data)
          end
        end
      end
    rescue IOError, SystemCallError, IO::TimeoutError
      nil
    ensure
      untrack(upstream)
      upstream.close unless upstream.closed?
    end

    def track(socket)
      @lock.synchronize { @sockets << socket }
    end

    def untrack(socket)
      @lock.synchronize { @sockets.delete(socket) }
    end

    def refuse(client, status, reason)
      body = "#{REFUSAL}: #{reason}\n"
      client.write("HTTP/1.1 #{status} #{Rack::Utils::HTTP_STATUS_CODES[status]}\r\nContent-Type: text/plain\r\n" \
                   "#{"#{REFUSED_HEADER}: 1\r\n" if status == 403}" \
                   "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      true
    rescue IOError, SystemCallError, IO::TimeoutError
      true
    end
  end
end
