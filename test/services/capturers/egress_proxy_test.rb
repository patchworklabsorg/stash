require "test_helper"

# The proxy is plain Ruby sockets on 127.0.0.1. No tool runs and nothing leaves the machine: the
# "public" upstream is a local server that the test lets through by stubbing the check.
class Capturers::EgressProxyTest < ActiveSupport::TestCase
  setup do
    @proxy = Capturers::EgressProxy.new.start
  end

  teardown do
    @proxy.stop
    @upstream&.close
  end

  def ask(head)
    socket = TCPSocket.new("127.0.0.1", @proxy.port)
    socket.write(head)
    socket.close_write
    socket.read.tap { socket.close }
  end

  # A server on 127.0.0.1 that answers one request with what it read.
  def start_upstream
    @upstream = TCPServer.new("127.0.0.1", 0)
    Thread.new do
      client = @upstream.accept
      request = +""
      request << client.readpartial(4096) until request.include?("\r\n\r\n")
      client.write("HTTP/1.1 200 OK\r\nContent-Length: #{request.bytesize}\r\n\r\n#{request}")
      client.close
    rescue IOError
      nil
    end
    @upstream.addr[1]
  end

  test "CONNECT to a private host is refused with 403" do
    answer = ask("CONNECT intranet.example:443 HTTP/1.1\r\nHost: intranet.example:443\r\n\r\n")

    assert_match %r{\AHTTP/1.1 403 Forbidden}, answer
    assert_includes answer, "10.0.0.5, a private or internal address"
  end

  test "a plain http request to a loopback address is refused" do
    answer = ask("GET http://127.0.0.1:6379/ HTTP/1.1\r\nHost: 127.0.0.1:6379\r\n\r\n")

    assert_match %r{\AHTTP/1.1 403 Forbidden}, answer
  end

  test "a request that is not an absolute http URL is refused" do
    assert_match %r{\AHTTP/1.1 400}, ask("GET /local HTTP/1.1\r\nHost: x\r\n\r\n")
  end

  test "an absolute https URL without CONNECT is refused, so it never goes out as plain text" do
    answer = ask("GET https://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n")

    assert_match %r{\AHTTP/1.1 400}, answer
    assert_includes answer, "use CONNECT"
  end

  test "a plain http request to an allowed host is sent on in origin form, without proxy headers" do
    port = start_upstream
    answer = stub_method(NetworkGuard, :addresses_for!, [ "127.0.0.1" ]) do
      ask("GET http://public.example:#{port}/a?b=1 HTTP/1.1\r\nHost: public.example\r\n" \
          "Proxy-Authorization: secret\r\nConnection: keep-alive\r\n\r\n")
    end

    assert_match %r{\AHTTP/1.1 200 OK}, answer
    assert_includes answer, "GET /a?b=1 HTTP/1.1\r\nHost: public.example\r\nConnection: close\r\n"
    assert_not_includes answer, "Proxy-Authorization"
    assert_not_includes answer, "keep-alive"
  end

  test "CONNECT to an allowed host opens a tunnel" do
    port = start_upstream
    answer = stub_method(NetworkGuard, :addresses_for!, [ "127.0.0.1" ]) do
      ask("CONNECT public.example:#{port} HTTP/1.1\r\n\r\nPING / HTTP/1.1\r\n\r\n")
    end

    assert answer.start_with?("HTTP/1.1 200 Connection Established\r\n\r\nHTTP/1.1 200 OK")
    assert_includes answer, "PING / HTTP/1.1"
  end

  test "the env points every proxy variable at the proxy and clears no_proxy" do
    env = Capturers::EgressProxy.env

    assert_match %r{\Ahttp://127\.0\.0\.1:\d+\z}, env["https_proxy"]
    assert_equal env["https_proxy"], env["http_proxy"]
    assert_equal env["https_proxy"], env["HTTPS_PROXY"]
    assert_equal "", env["no_proxy"]
  end

  test "a refusal is recorded on the proxy" do
    ask("CONNECT intranet.example:443 HTTP/1.1\r\n\r\n")

    assert_equal 1, @proxy.refusals.size
    assert_includes @proxy.refusals.first, "intranet.example: intranet.example resolves to 10.0.0.5"
  end

  test "bytes sent right after the head go on to the upstream" do
    port = start_upstream
    answer = stub_method(NetworkGuard, :addresses_for!, [ "127.0.0.1" ]) do
      ask("POST http://public.example:#{port}/x HTTP/1.1\r\nHost: public.example\r\nContent-Length: 4\r\n\r\nBODY")
    end

    assert_includes answer, "POST /x HTTP/1.1"
  end

  test "a client that sends no full head in time gets nothing" do
    proxy = Capturers::EgressProxy.new(header_timeout: 0.2).start
    socket = TCPSocket.new("127.0.0.1", proxy.port)
    socket.write("CONNECT slow.example:443 HTTP/1.1\r\n")
    assert_equal "", socket.read.to_s
    socket.close
  ensure
    proxy&.stop
  end

  test "open gives each block its own proxy as the current one, and stops it after" do
    outer = Capturers::EgressProxy.current
    inner = nil
    Capturers::EgressProxy.open do |proxy|
      inner = proxy
      assert_same proxy, Capturers::EgressProxy.current
      assert_equal "http://127.0.0.1:#{proxy.port}", Capturers::EgressProxy.url
    end

    assert_same outer, Capturers::EgressProxy.current
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", inner.port) }
  end
end
