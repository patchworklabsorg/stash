require "test_helper"

# The links to the comparison of two commits. The clone URL is tested in git_test.rb, and the
# head commit in follows/fingerprint_test.rb.
class Capturers::GitRemoteTest < ActiveSupport::TestCase
  {
    "https://github.com/someone/project.git" => "https://github.com/someone/project/compare/a...b",
    "https://www.github.com/someone/project/tree/main/x.git" => "https://github.com/someone/project/compare/a...b",
    "https://gitlab.com/group/project" => "https://gitlab.com/group/project/-/compare/a...b",
    "https://gitlab.com/group/sub/project" => "https://gitlab.com/group/sub/project/-/compare/a...b",
    "https://gitlab.com/group/sub/project/-/tree/main" => "https://gitlab.com/group/sub/project/-/compare/a...b",
    "https://gitlab.com/group/project/tree/main" => "https://gitlab.com/group/project/-/compare/a...b",
    "https://codeberg.org/someone/project/src/branch/main" => "https://codeberg.org/someone/project/compare/a...b",
    "https://gitea.com/someone/project.git" => "https://gitea.com/someone/project/compare/a...b",
    "https://bitbucket.org/someone/project" => nil,
    "https://git.example.org/someone/project.git" => nil,
    "https://github.com/someone" => nil,
    "not a url" => nil
  }.each do |url, compare_url|
    test "#{url} compares at #{compare_url.inspect}" do
      actual = Capturers::GitRemote.compare_url(url, "a", "b")

      compare_url ? assert_equal(compare_url, actual) : assert_nil(actual)
    end
  end
end
