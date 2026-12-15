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

  test "a plain http request to an allowed host is sent on in origin form, without proxy headers" do
    port = start_upstream
    answer = stub_method(NetworkGuard, :address_for!, "127.0.0.1") do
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
    answer = stub_method(NetworkGuard, :address_for!, "127.0.0.1") do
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
end
