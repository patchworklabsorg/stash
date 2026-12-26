require "test_helper"

# The GitHub capturer reads the REST API. WebMock answers every request: nothing reaches GitHub.
class Capturers::GithubTest < ActiveSupport::TestCase
  API = "https://api.github.com".freeze

  setup do
    @workdir = Dir.mktmpdir
    archive = create_archive(url: "https://github.com/someone/project")
    @capture = archive.captures.create!(method_name: "github", status: "running", position: 0)
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  def json(body, status: 200)
    { status: status, body: JSON.generate(body), headers: { "Content-Type" => "application/json" } }
  end

  # Answers for every route of one repository, under `base`.
  def stub_repo(base, commits: json([ { "sha" => "abc" } ]), contributors: json([]))
    stub_request(:get, "#{API}#{base}").to_return(json({ "full_name" => "someone/project" }))
    stub_request(:get, "#{API}#{base}/releases?per_page=100").to_return(json([]))
    stub_request(:get, "#{API}#{base}/commits?per_page=100").to_return(commits)
    stub_request(:get, "#{API}#{base}/contributors?per_page=100").to_return(contributors)
    stub_request(:get, "#{API}#{base}/readme").to_return(status: 200, body: "# Project\n")
  end

  def record
    JSON.parse(File.read(File.join(@workdir, "github.json")))
  end

  test "keeps the repository record and the README" do
    stub_repo("/repos/someone/project")

    outputs = Capturers::Github.new(@capture, @workdir).call

    assert_equal %w[github.json README.md], outputs.map(&:filename)
    assert_equal "someone/project", record.dig("repository", "full_name")
    assert_equal [ { "sha" => "abc" } ], record["commits"]
  end

  test "an empty repository has no commits, and the capture still succeeds" do
    stub_repo("/repos/someone/project", commits: json({ "message" => "Git Repository is empty." }, status: 409),
      contributors: { status: 204 })

    Capturers::Github.new(@capture, @workdir).call

    assert_equal [], record["commits"]
    assert_equal [], record["contributors"]
  end

  test "a list that GitHub still computes fails the capture, and is not stored as empty" do
    stub_repo("/repos/someone/project", contributors: json({}, status: 202))

    error = assert_raises(Capturers::ToolFailed) { Capturers::Github.new(@capture, @workdir).call }

    assert_includes error.message, "202"
  end

  test "a renamed repository follows GitHub's redirect" do
    [ "", "/releases?per_page=100", "/commits?per_page=100", "/contributors?per_page=100", "/readme" ].each do |suffix|
      stub_request(:get, "#{API}/repos/someone/project#{suffix}")
        .to_return(status: 301, headers: { "Location" => "#{API}/repositories/42#{suffix}" })
    end
    stub_repo("/repositories/42")

    Capturers::Github.new(@capture, @workdir).call

    assert_equal "someone/project", record.dig("repository", "full_name")
    assert_includes @capture.log, "GitHub moved /repos/someone/project to /repositories/42"
  end

  test "a redirect away from api.github.com is not followed" do
    stub_request(:get, "#{API}/repos/someone/project")
      .to_return(status: 301, headers: { "Location" => "https://evil.example/repos/x" })

    error = assert_raises(Capturers::ToolFailed) { Capturers::Github.new(@capture, @workdir).call }
    assert_includes error.message, "no usable Location"
  end

  test "a redirect loop stops" do
    stub_request(:get, "#{API}/repos/someone/project")
      .to_return(status: 301, headers: { "Location" => "/repos/someone/project" })

    error = assert_raises(Capturers::ToolFailed) { Capturers::Github.new(@capture, @workdir).call }
    assert_includes error.message, "redirected more than 3 times"
  end

  test "a redirect with no Location, or outside /repos/, is not followed" do
    stub_request(:get, "#{API}/repos/someone/project").to_return(status: 301, headers: { "Location" => "" })
    assert_raises(Capturers::ToolFailed) { Capturers::Github.new(@capture, @workdir).call }

    stub_request(:get, "#{API}/repos/someone/project").to_return(status: 301, headers: { "Location" => "#{API}/user" })
    assert_raises(Capturers::ToolFailed) { Capturers::Github.new(@capture, @workdir).call }
  end

  test "a private repository that pwlbot cannot read asks for an invite when a token is set" do
    stub_request(:get, "#{API}/repos/someone/project").to_return(status: 404, body: "")
    stub_request(:get, "#{API}/user/repository_invitations?page=1&per_page=100").to_return(status: 200, body: "[]")

    error = with_env("GITHUB_TOKEN" => "ghp_test") do
      assert_raises(Capturers::NotPublic) { Capturers::Github.new(@capture, @workdir).call }
    end
    assert_equal 404, error.http_status
    assert_includes error.message, "invite pwlbot to the repository with read access"
    assert_requested :get, "#{API}/repos/someone/project", headers: { "Authorization" => "Bearer ghp_test" }
  end

  test "a private repository asks the owner to make it public when no token is set" do
    stub_request(:get, "#{API}/repos/someone/project").to_return(status: 404, body: "")

    error = with_env("GITHUB_TOKEN" => nil) do
      assert_raises(Capturers::NotPublic) { Capturers::Github.new(@capture, @workdir).call }
    end
    assert_includes error.message, "Ask the owner to make it public"
    assert_not_includes error.message, "pwlbot"
  end

  test "the token is not in the log" do
    stub_repo("/repos/someone/project")

    with_env("GITHUB_TOKEN" => "ghp_test") { Capturers::Github.new(@capture, @workdir).call }

    assert @capture.log.present?
    assert_not_includes @capture.log, "ghp_test"
  end

  test "a pending invitation of pwlbot is accepted, and the capture goes on" do
    stub_repo("/repos/someone/project")
    stub_request(:get, "#{API}/repos/someone/project").to_return({ status: 404, body: "" }, json({ "full_name" => "someone/project" }))
    stub_request(:get, "#{API}/user/repository_invitations?page=1&per_page=100")
      .to_return(json([ { "id" => 3, "repository" => { "full_name" => "someone/project" } } ]))
    accept = stub_request(:patch, "#{API}/user/repository_invitations/3").to_return(status: 204)

    with_env("GITHUB_TOKEN" => "ghp_test") { Capturers::Github.new(@capture, @workdir).call }

    assert_requested accept
    assert_equal "someone/project", record.dig("repository", "full_name")
    assert_includes @capture.log, "accepted the invitation of pwlbot"
  end
end
