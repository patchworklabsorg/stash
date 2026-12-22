require "test_helper"

class StatusReports::GithubCheckTest < ActiveSupport::TestCase
  URL = "https://api.github.com/rate_limit".freeze
  TOKEN = "not-a-real-token".freeze

  def check
    with_env("GITHUB_TOKEN" => TOKEN) { StatusReports::GithubCheck.call }
  end

  test "without a token, GitHub is not asked" do
    assert_equal({ result: "not_set" }, with_env("GITHUB_TOKEN" => " ") { StatusReports::GithubCheck.call })
    assert_not_requested :get, URL
  end

  test "a token that works: the rate limit and the expiry, never the token" do
    stub_request(:get, URL).with(headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(body: { resources: { core: { limit: 5000, remaining: 4321, reset: 1 } } }.to_json,
        headers: { "github-authentication-token-expiration" => "2027-01-02 03:04:05 UTC" })

    data = check

    assert_equal({ result: "works", limit: 5000, remaining: 4321, expires_at: "2027-01-02 03:04:05 UTC" }, data)
    assert_not_includes data.to_json, TOKEN
  end

  test "a rejected token, an error and a bad answer" do
    stub_request(:get, URL).to_return({ status: 401 }, { status: 503 }, { body: "<html>" })

    assert_equal({ result: "rejected" }, check)
    assert_equal({ result: "no_answer", detail: "GitHub answered 503" }, check)
    assert_equal({ result: "no_answer", detail: "JSON::ParserError" }, check)
  end

  test "an error of the request does not put its message in the report" do
    stub_request(:get, URL).to_raise(SocketError.new("Bearer #{TOKEN}"))

    assert_not_includes check.to_json, TOKEN
  end

  test "a token that works is asked about once a day, any other answer at the next run" do
    stub_request(:get, URL).to_return(status: 401)
    StatusReport.store!("github", { result: "works" }, now: 22.hours.ago)
    assert_nil check
    assert_equal "not_set", with_env("GITHUB_TOKEN" => nil) { StatusReports::GithubCheck.call }[:result]

    StatusReport.store!("github", { result: "works" }, now: 24.hours.ago)
    assert_equal "rejected", check[:result]
    StatusReport.store!("github", { result: "no_answer" })
    assert_equal "rejected", check[:result]
  end
end
