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

  # The API answer for a GitHub repository, and the answer of its page on github.com.
  def look_at_github(api:, page:, path: "someone/project")
    stub_request(:get, "https://api.github.com/repos/#{path}").to_return(status: api, body: "{}")
    stub_request(:any, "https://github.com/#{path}").to_return(status: page)
    Rails.cache.clear
    with_env("GITHUB_TOKEN" => nil) { Sources::Look.call("https://github.com/#{path}") }
  end

  test "a GitHub repository is live, gone or private, blocked, or gives no answer" do
    assert_equal "live", look_at_github(api: 200, page: 200)
    assert_equal "not_public", look_at_github(api: 404, page: 404)
    assert_equal "not_public", look_at_github(api: 404, page: 503)
    assert_equal "gone", look_at_github(api: 451, page: 451)
    assert_nil look_at_github(api: 403, page: 404)
    assert_nil look_at_github(api: 403, page: 200)
  end

  test "a page of a git host that only looks like a repository is live" do
    assert_equal "live", look_at_github(api: 404, page: 200, path: "advisories/GHSA-1")

    url = "https://gitlab.com/-/snippets/1"
    stub_request(:head, url).to_return(status: 200)
    assert_equal "live", look_with_git(url, 128, "fatal: repository not found")
  end

  test "a private page of a git host that is no repository is gone or private" do
    url = "https://github.com/orgs/acme/projects/3"
    stub_request(:any, url).to_return(status: 404)

    assert_equal "not_public", Sources::Look.call(url)
  end

  test "a repository on another host is asked with git" do
    url = "https://codeberg.org/someone/project"
    stub_request(:any, url).to_return(status: 404)

    assert_equal "live", look_with_git(url, 0, "#{"a" * 40}\tHEAD\n")
    assert_equal "not_public", look_with_git(url, 128, "fatal: could not read Username for 'https://codeberg.org': terminal prompts disabled")
    assert_equal "not_public", look_with_git(url, 128, "fatal: repository 'https://codeberg.org/someone/project/' not found")
    assert_nil look_with_git(url, 128, "fatal: unable to access: The requested URL returned error: 403")
    assert_nil look_with_git(url, 128, "fatal: unable to access: The requested URL returned error: 502")
  end

  test "a git host that sends a private repository to its sign-in page is gone or private" do
    url = "https://gitlab.com/someone/project"
    stub_request(:head, url).to_return(status: 302, headers: { "Location" => "https://gitlab.com/users/sign_in" })
    stub_request(:head, "https://gitlab.com/users/sign_in").to_return(status: 200)

    assert_equal "not_public", look_with_git(url, 128, "fatal: could not read Username")
  end

  test "a public file named like a sign-in page is live" do
    url = "https://raw.githubusercontent.com/someone/project/main/login.js"
    stub_request(:head, url).to_return(status: 200)

    assert_equal "live", Sources::Look.call(url)
  end

  test "a short link to a private page of a git host is gone or private" do
    short = "https://short.example/x"
    stub_request(:any, short).to_return(status: 302, headers: { "Location" => "https://github.com/someone/project" })
    stub_request(:any, "https://github.com/someone/project").to_return(status: 404)
    assert_equal "not_public", Sources::Look.call(short)

    stub_request(:any, short).to_return(status: 302, headers: { "Location" => "https://gitlab.com/users/sign_in" })
    stub_request(:any, "https://gitlab.com/users/sign_in").to_return(status: 200)
    assert_equal "not_public", Sources::Look.call(short)
  end

  test "a short link to a video says as little as the video" do
    stub_request(:head, "https://short.example/x").to_return(status: 301, headers: { "Location" => "https://www.youtube.com/watch?v=abc" })
    stub_request(:head, "https://www.youtube.com/watch?v=abc").to_return(status: 200)

    assert_equal "unknown", Sources::Look.call("https://short.example/x")
  end
end
