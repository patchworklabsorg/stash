require "test_helper"
require "support/event_endpoints"

class Events::SenderTest < ActiveSupport::TestCase
  include EventEndpoints

  def post_to(url, addresses: nil)
    endpoint = Events::Endpoint.new(client_id: "krater", url: url, secret: EVENTS_SECRET)
    return Events::Sender.post(endpoint, create_delivery) unless addresses

    stub_method(NetworkGuard, :addresses, addresses) { Events::Sender.post(endpoint, create_delivery) }
  end

  test "the request carries the event, and its signature verifies as docs/api.md says" do
    delivery = create_delivery
    request = nil
    stub_request(:post, EVENTS_URL).with { |r| request = r }.to_return(status: 204)

    code = with_event_endpoint { Events::Sender.post(Events::Endpoints.for("krater"), delivery) }

    assert_equal 204, code
    assert_equal delivery.body, request.body
    assert_equal delivery.public_id, JSON.parse(request.body)["id"]
    headers = request.headers
    assert_equal "follow.stopped", headers["X-Stash-Event"]
    assert_equal delivery.public_id, headers["X-Stash-Event-Id"]
    timestamp = headers["X-Stash-Timestamp"]
    assert_in_delta Time.current.to_i, timestamp.to_i, 5
    expected = "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", EVENTS_SECRET, "#{timestamp}.#{request.body}")}"
    assert_equal expected, headers["X-Stash-Signature"]
    assert_not_includes headers.to_s + request.body, EVENTS_SECRET
  end

  test "the private network is reachable, with http too" do
    stub_request(:post, "http://krater.example/events").to_return(status: 200)

    %w[10.0.0.5 172.16.0.5 192.168.1.5 100.100.0.5 fd00::1].each do |ip|
      assert_equal 200, post_to("http://krater.example/events", addresses: [ ip ]), ip
    end
  end

  test "loopback, link-local and the other special addresses stay refused" do
    %w[127.0.0.1 ::1 169.254.169.254 fe80::1 0.0.0.0 :: 224.0.0.1 192.0.2.1 100.100.100.200 fd00:ec2::254 fd20:ce::254 ::ffff:10.0.0.1 ::ffff:127.0.0.1].each do |ip|
      assert_raises(Events::Sender::Refused, ip) { post_to("https://krater.example/events", addresses: [ ip ]) }
      assert_raises(Events::Sender::Refused, ip) { post_to("https://krater.example/events", addresses: [ "10.0.0.5", ip ]) }
    end
    assert_not_requested :post, /krater/
  end

  test "a public address needs https" do
    assert_raises(Events::Sender::Refused) { post_to("http://krater.example/events") }
    assert_raises(Events::Sender::Refused) { post_to("http://krater.example/events", addresses: [ "10.0.0.5", FakeDns::PUBLIC ]) }
    assert_not_requested :post, /krater/
  end

  test "a redirect is an answer, not a place to go" do
    stub_request(:post, EVENTS_URL).to_return(status: 307, headers: { "Location" => "http://10.0.0.9/" })

    assert_equal 307, post_to(EVENTS_URL)
    assert_not_requested :any, "http://10.0.0.9/"
  end

  # The guard for captures knows nothing of the configured endpoints.
  test "a capture and an archive still cannot reach a configured private endpoint" do
    with_event_endpoint(url: "http://intranet.example/events") do
      assert_raises(NetworkGuard::PrivateAddress) { NetworkGuard.addresses_for!("intranet.example") }
      assert_raises(Capturers::PrivateAddress) { Capturers::Download.start(URI("http://intranet.example/events")) { flunk } }
      assert_not Archive.new(url: "http://intranet.example/events").valid?
    end
  end
end

# A real socket: what WebMock cannot show.
class Events::SenderSocketTest < ActiveSupport::TestCase
  include EventEndpoints

  setup do
    # Off, not only open: WebMock reads the whole body of a real answer.
    WebMock.disable!
    @server = TCPServer.new("127.0.0.1", 0)
  end

  teardown do
    @server.close
    WebMock.enable!
  end

  # The sender believes the address is private and connects to the local server.
  def post_to_server(host: "krater.example")
    endpoint = Events::Endpoint.new(client_id: "krater", url: "http://#{host}:#{@server.addr[1]}/events", secret: EVENTS_SECRET)
    stub_method(Events::Sender, :private_network?, true) do
      stub_method(NetworkGuard, :addresses, [ "127.0.0.1" ]) { Events::Sender.post(endpoint, create_delivery) }
    end
  end

  test "it connects to the checked address with the host name, past a proxy in the environment, and does not read the body" do
    lines = []
    thread = Thread.new do
      client = @server.accept
      while (line = client.gets) && line != "\r\n"
        lines << line.chomp
      end
      # A body that never comes: the sender must not wait for it.
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n")
      sleep 5
    end

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    code = with_env("http_proxy" => "http://127.0.0.1:1", "HTTP_PROXY" => nil) { post_to_server }

    assert_equal 200, code
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
    assert_equal "POST /events HTTP/1.1", lines.first
    assert_includes lines, "Host: krater.example:#{@server.addr[1]}"
  ensure
    thread&.kill
  end
end
