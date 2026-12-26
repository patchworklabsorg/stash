require "test_helper"
require "support/fake_weave"

# The access check asks the GitHub REST API. WebMock answers: nothing reaches GitHub.
class Api::V1::AccessControllerTest < ActionDispatch::IntegrationTest
  include FakeWeave

  TOKEN = "patch-app-token".freeze
  REPO_API = "https://api.github.com/repos/someone/secret".freeze
  INVITATIONS = "https://api.github.com/user/repository_invitations?page=1&per_page=100".freeze

  def check(url, token: TOKEN)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_access_path, params: { url: url }, headers: { "Authorization" => "Bearer #{token}" }
    end
    response.parsed_body
  end

  test "no token is 401" do
    get api_v1_access_path, params: { url: "https://github.com/someone/secret" }

    assert_response :unauthorized
  end

  test "a connection that Weave closes is 503, not 500" do
    with_fake_weave do
      stub_request(:post, INTROSPECT_URL).to_raise(EOFError)
      get api_v1_access_path, params: { url: "https://github.com/someone/secret" }, headers: { "Authorization" => "Bearer #{TOKEN}" }
    end

    assert_response :service_unavailable
  end

  test "a repository that GitHub shows to the token is readable" do
    stub_request(:get, REPO_API).with(headers: { "Authorization" => "Bearer ghp_test" }).to_return(status: 200, body: "{}")

    body = with_env("GITHUB_TOKEN" => "ghp_test") { check("https://github.com/someone/secret/tree/main") }

    assert_response :ok
    assert_equal "readable", body["result"]
    assert_equal "pwlbot", body["bot"]
    assert_nil body["hint"]
  end

  test "a 404 needs access, and the hint asks for pwlbot" do
    stub_request(:get, REPO_API).to_return(status: 404, body: "")
    stub_request(:get, INVITATIONS).to_return(status: 200, body: "[]")

    body = with_env("GITHUB_TOKEN" => "ghp_test") { check("https://github.com/someone/secret") }

    assert_equal "needs_access", body["result"]
    assert_includes body["hint"], "invite pwlbot to it with read access"
  end

  test "a pending invitation of pwlbot to the repository is accepted, and the repository is readable" do
    stub_request(:get, REPO_API).to_return({ status: 404, body: "" }, { status: 200, body: "{}" })
    stub_request(:get, INVITATIONS).to_return(status: 200, body: JSON.generate([
      { id: 7, repository: { full_name: "someone/other" } }, { id: 9, repository: { full_name: "Someone/Secret" } }
    ]))
    accept = stub_request(:patch, "https://api.github.com/user/repository_invitations/9").to_return(status: 204)

    body = with_env("GITHUB_TOKEN" => "ghp_test") { check("https://github.com/someone/secret") }

    assert_equal "readable", body["result"]
    assert_requested accept
    assert_not_requested :patch, "https://api.github.com/user/repository_invitations/7"
  end

  test "a path that is not a repository name is not_checked" do
    [ "https://github.com/someone/..", "https://github.com/someone/.git", "https://github.com/../x" ].each do |url|
      assert_equal "not_checked", check(url)["result"], url
    end
    assert_not_requested :get, /api\.github\.com/
  end

  test "GitHub that cannot be reached is not_checked" do
    stub_request(:get, REPO_API).to_raise(Errno::ECONNREFUSED)

    assert_equal "not_checked", check("https://github.com/someone/secret")["result"]
  end

  test "without a Stash token, a 404 asks to make the repository public" do
    stub_request(:get, REPO_API).to_return(status: 404, body: "")

    body = with_env("GITHUB_TOKEN" => nil) { check("https://github.com/someone/secret") }

    assert_equal "needs_access", body["result"]
    assert_not_includes body["hint"], "pwlbot"
    assert_nil body["bot"]
    assert_not_requested :get, INVITATIONS
    assert_requested(:get, REPO_API) { |request| !request.headers.key?("Authorization") }
  end

  test "a renamed repository is readable" do
    stub_request(:get, REPO_API).to_return(status: 301, headers: { "Location" => "https://api.github.com/repositories/42" })

    assert_equal "readable", check("https://github.com/someone/secret")["result"]
  end

  test "a rate limit, an error or a bad Stash token is not_checked" do
    [ 403, 429, 500, 401 ].each do |status|
      stub_request(:get, REPO_API).to_return(status: status, body: "")

      assert_equal "not_checked", check("https://github.com/someone/secret")["result"], status.to_s
    end
  end

  test "a URL that is not a GitHub repository is not_checked, and GitHub is not asked" do
    body = check("https://gitlab.com/someone/secret")

    assert_equal "not_checked", body["result"]
    assert_not_requested :get, /api\.github\.com/
  end

  test "a missing url is 422" do
    check("")

    assert_response :unprocessable_content
    assert_equal "url_required", response.parsed_body["error"]
  end

  test "an invitation that another caller accepted first still gets a second look" do
    stub_request(:get, REPO_API).to_return({ status: 404, body: "" }, { status: 200, body: "{}" })
    stub_request(:get, INVITATIONS).to_return(status: 200, body: JSON.generate([ { id: 9, repository: { full_name: "someone/secret" } } ]))
    stub_request(:patch, "https://api.github.com/user/repository_invitations/9").to_return(status: 404)

    body = with_env("GITHUB_TOKEN" => "ghp_test") { check("https://github.com/someone/secret") }

    assert_equal "readable", body["result"]
  end

  test "a malformed invitation list is not_checked or needs_access, never a 500" do
    stub_request(:get, REPO_API).to_return(status: 404, body: "")
    stub_request(:get, INVITATIONS).to_return(status: 200, body: JSON.generate([ { id: 9, repository: "someone/secret" } ]))

    body = with_env("GITHUB_TOKEN" => "ghp_test") { check("https://github.com/someone/secret") }

    assert_response :ok
    assert_equal "needs_access", body["result"]
  end
end
