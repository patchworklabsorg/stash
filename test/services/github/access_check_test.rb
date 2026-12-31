require "test_helper"

class Github::AccessCheckTest < ActiveSupport::TestCase
  URL = "https://github.com/someone/project/blob/main/gone.md".freeze
  API = "https://api.github.com".freeze

  def hidden?(token: "test-token")
    with_env("GITHUB_TOKEN" => token) { Github::AccessCheck.new.hidden_from_visitors?(URL) }
  end

  test "a private repository that Stash can read is hidden from visitors, a public one is not" do
    { true => true, false => false }.each do |is_private, hidden|
      stub_request(:get, "#{API}/repos/someone/project").to_return(status: 200, body: { private: is_private }.to_json)
      assert_equal hidden, hidden?
    end
  end

  test "a repository that Stash cannot read is not hidden, unless pwlbot has an invitation" do
    stub_request(:get, "#{API}/repos/someone/project").to_return(status: 404)
    invitations = stub_request(:get, "#{API}/user/repository_invitations?page=1&per_page=100").to_return(status: 200, body: "[]")
    assert_not hidden?

    remove_request_stub(invitations)
    stub_request(:get, "#{API}/user/repository_invitations?page=1&per_page=100")
      .to_return(status: 200, body: [ { id: 7, repository: { full_name: "someone/project" } } ].to_json)
    stub_request(:patch, "#{API}/user/repository_invitations/7").to_return(status: 204)
    assert hidden?
  end

  test "with no clear answer from GitHub, a 404 proves nothing" do
    stub_request(:get, "#{API}/repos/someone/project").to_return({ status: 500 }, { status: 301 }).then.to_timeout
    3.times { assert hidden? }
  end

  test "without a token, Stash reads what a visitor reads" do
    assert_not hidden?(token: nil)
  end
end
