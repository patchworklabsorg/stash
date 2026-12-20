require "test_helper"

class Capturers::GithubTokenTest < ActiveSupport::TestCase
  test "without a token there is no git config, no header and the public advice" do
    with_env("GITHUB_TOKEN" => nil) do
      assert_equal({}, Capturers::GithubToken.git_env)
      assert_equal({}, Capturers::GithubToken.headers_for(URI("https://github.com/o/r.git/info/lfs")))
      assert_equal "Ask the owner to make it public, then run the archive again.", Capturers::GithubToken.advice
    end
  end

  test "the header goes to https://github.com only" do
    with_env("GITHUB_TOKEN" => "ghp_test") do
      assert Capturers::GithubToken.headers_for(URI("https://github.com/o/r.git/info/lfs")).key?("Authorization")
      [ "http://github.com/o/r", "https://github.com.evil.example/o/r", "https://gitlab.com/o/r",
        "https://api.github.com.evil.example/x" ].each do |url|
        assert_equal({}, Capturers::GithubToken.headers_for(URI(url)), url)
      end
    end
  end

  test "a token with a trailing newline from the env file is stripped" do
    with_env("GITHUB_TOKEN" => "ghp_test\n") { assert_equal "ghp_test", Capturers::GithubToken.value }
    with_env("GITHUB_TOKEN" => "  \n") { assert_nil Capturers::GithubToken.value }
  end

  test "the not_public hint names pwlbot only when a token is set" do
    with_env("GITHUB_TOKEN" => "ghp_test") { assert_includes Capturers.hint("not_public"), "invite pwlbot" }
    with_env("GITHUB_TOKEN" => nil) { assert_not_includes Capturers.hint("not_public"), "pwlbot" }
  end
end
