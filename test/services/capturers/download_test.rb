require "test_helper"

# Download connects to the address NetworkGuard checked. WebMock answers the public requests.
class Capturers::DownloadTest < ActiveSupport::TestCase
  setup do
    @dir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  test "a private host is refused before any request" do
    error = assert_raises(Capturers::PrivateAddress) do
      Capturers::Download.fetch("http://metadata.example/latest/meta-data/", to: File.join(@dir, "x"))
    end

    assert_includes error.message, "169.254.169.254"
    assert_equal "private_address", error.code
  end

  test "a redirect to a private host is refused" do
    stub_request(:get, "https://example.org/file.pdf").to_return(status: 302, headers: { "Location" => "http://10.0.0.9/admin" })

    assert_raises(Capturers::PrivateAddress) do
      Capturers::Download.fetch("https://example.org/file.pdf", to: File.join(@dir, "x"))
    end
  end

  test "headers go to the first host only" do
    stub_request(:get, "https://lfs.example/obj").with(headers: { "Authorization" => "Bearer t" })
      .to_return(status: 302, headers: { "Location" => "https://cdn.example/obj" })
    cdn = stub_request(:get, "https://cdn.example/obj").to_return(status: 200, body: "data")

    Capturers::Download.fetch("https://lfs.example/obj", to: File.join(@dir, "x"), headers: { "Authorization" => "Bearer t" })

    assert_requested cdn
    assert_not_requested :get, "https://cdn.example/obj", headers: { "Authorization" => "Bearer t" }
  end

  test "a URL that is not http is refused" do
    assert_raises(Capturers::ToolFailed) do
      Capturers::Download.fetch("file:///etc/passwd", to: File.join(@dir, "x"))
    end
  end

  test "a redirect with no Location is a ToolFailed" do
    stub_request(:get, "https://example.org/x").to_return(status: 302)

    error = assert_raises(Capturers::ToolFailed) { Capturers::Download.fetch("https://example.org/x", to: File.join(@dir, "x")) }
    assert_includes error.message, "no Location"
  end

  test "a header value with a line break is a ToolFailed, not a crash" do
    assert_raises(Capturers::ToolFailed) do
      Capturers::Download.fetch("https://example.org/x", to: File.join(@dir, "x"), headers: { "X" => "a\r\nB: c" })
    end
  end

  test "a garbled answer is a ToolFailed" do
    stub_request(:get, "https://example.org/x").to_raise(Net::HTTPBadResponse)

    assert_raises(Capturers::ToolFailed) { Capturers::Download.fetch("https://example.org/x", to: File.join(@dir, "x")) }
  end

  test "a download past its deadline is a Timeout" do
    stub_request(:get, "https://example.org/x").to_return(body: "data")

    assert_raises(Capturers::Timeout) do
      Capturers::Download.fetch("https://example.org/x", to: File.join(@dir, "x"), deadline: 1.second.ago)
    end
  end
end
