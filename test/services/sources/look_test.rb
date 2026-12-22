require "test_helper"

# Sources::Look. WebMock answers the HTTP requests, FakeDns the names, and git is stubbed.
class Sources::LookTest < ActiveSupport::TestCase
  PAGE = "https://example.org/project".freeze

  # Runs a look with a fake git that answers [exit status, output].
  def look_with_git(url, status, output)
    run = lambda do |*|
      Capturers::Subprocess::Result.new(status: Struct.new(:exitstatus) { def success? = exitstatus.zero? }.new(status), output: output)
    end
    stub_method(Capturers::Subprocess, :run, run) { Sources::Look.call(url) }
  end

  test "a page that answers is live, after its redirects too" do
    stub_request(:head, PAGE).to_return(status: 301, headers: { "Location" => "https://www.example.org/new" })
    stub_request(:head, "https://www.example.org/new").to_return(status: 200)

    assert_equal "live", Sources::Look.call(PAGE)
  end

  test "404, 410 and 451 are gone, and 401 is not public" do
    { 404 => "gone", 410 => "gone", 451 => "gone", 401 => "not_public" }.each do |status, state|
      stub_request(:any, PAGE).to_return(status: status)

      assert_equal state, Sources::Look.call(PAGE), status.to_s
    end
  end

  test "a server that answers HEAD with a 404 gets a GET" do
    stub_request(:head, PAGE).to_return(status: 404)
    stub_request(:get, PAGE).to_return(status: 200, body: "here")

    assert_equal "live", Sources::Look.call(PAGE)
  end

  test "a refusal, an error or a timeout is no answer" do
    [ 403, 429, 500, 503 ].each do |status|
      stub_request(:any, PAGE).to_return(status: status)

      assert_nil Sources::Look.call(PAGE), status.to_s
    end
    stub_request(:any, PAGE).to_timeout
    assert_nil Sources::Look.call(PAGE)
  end

  test "a private address is refused with no request, also behind a redirect" do
    assert_nil Sources::Look.call("http://intranet.example/page")
    assert_nil Sources::Look.call("https://intranet.example/team/app.git")

    stub_request(:head, PAGE).to_return(status: 302, headers: { "Location" => "http://10.0.0.9/" })
    assert_nil Sources::Look.call(PAGE)
    assert_not_requested :any, /10\.0\.0\.9|intranet/
  end

  test "a host name that does not exist is gone; a resolver that fails is no answer" do
    { Socket::EAI_NONAME => "gone", Socket::EAI_AGAIN => nil }.each do |code, state|
      error = Socket::ResolutionError.new("getaddrinfo")
      error.define_singleton_method(:error_code) { code }

      result = stub_method(NetworkGuard, :addresses, ->(_host) { raise error }) { Sources::Look.call(PAGE) }
      state ? assert_equal(state, result) : assert_nil(result)
    end
  end

  test "a 200 from a video host says nothing, and a 404 is gone" do
    url = "https://www.youtube.com/watch?v=abc"
    stub_request(:head, url).to_return(status: 200)
    assert_equal "unknown", Sources::Look.call(url)

    stub_request(:any, url).to_return(status: 404)
    assert_equal "gone", Sources::Look.call(url)
  end

  test "a Google document that is not shared is not public" do
    url = "https://docs.google.com/document/d/1AbC/edit"
    stub_request(:any, url).to_return(status: 404)
    assert_equal "not_public", Sources::Look.call(url)

    stub_request(:head, url).to_return(status: 302, headers: { "Location" => "https://accounts.google.com/v3/signin" })
    stub_request(:head, "https://accounts.google.com/v3/signin").to_return(status: 200)
    assert_equal "not_public", Sources::Look.call(url)
  end

  test "a GitHub repository is live, gone or private, or gives no answer" do
    { 200 => "live", 404 => "not_public", 403 => nil }.each do |status, state|
      stub_request(:get, "https://api.github.com/repos/someone/p#{status}").to_return(status: status, body: "{}")

      result = with_env("GITHUB_TOKEN" => nil) { Sources::Look.call("https://github.com/someone/p#{status}") }
      state ? assert_equal(state, result) : assert_nil(result)
    end
  end

  test "a repository on another host is asked with git" do
    url = "https://codeberg.org/someone/project"

    assert_equal "live", look_with_git(url, 0, "#{"a" * 40}\tHEAD\n")
    assert_equal "not_public", look_with_git(url, 128, "fatal: could not read Username for 'https://codeberg.org': terminal prompts disabled")
    assert_equal "not_public", look_with_git(url, 128, "fatal: repository 'https://codeberg.org/someone/project/' not found")
    assert_nil look_with_git(url, 128, "fatal: unable to access: The requested URL returned error: 403")
    assert_nil look_with_git(url, 128, "fatal: unable to access: The requested URL returned error: 502")
  end
end
