require "test_helper"

# A tool that exits with an error becomes NotPublic or NotFound when its output says why, and
# stays ToolFailed otherwise. The subprocess is stubbed: nothing runs.
class Capturers::ToolFailureTest < ActiveSupport::TestCase
  setup do
    @workdir = Dir.mktmpdir
    archive = create_archive(url: "https://github.com/someone/secret")
    @capture = archive.captures.create!(method_name: "git", status: "running", position: 0)
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  # Subprocess.run that answers the given lines as the tool's output and exits 128. The
  # classification reads that output, not the log, so the URL on the command line never counts.
  def failing_run(_capture, *lines)
    status = Struct.new(:exitstatus) { def success? = false }.new(128)
    lambda do |*_command, **_options|
      Capturers::Subprocess::Result.new(status: status, output: lines.join("\n"))
    end
  end

  test "the URL on the command line does not decide the code" do
    archive = create_archive(url: "https://github.com/someone/private-404-login")
    capture = archive.captures.create!(method_name: "git", status: "running", position: 0)

    stub_method(Capturers::Subprocess, :run, failing_run(capture, "fatal: the remote end hung up unexpectedly")) do
      assert_raises(Capturers::ToolFailed) { Capturers::Git.new(capture, @workdir).call }
    end
    assert_includes capture.log, "private-404-login", "the command line is logged"
  end

  test "git clone of a private repository is not_public" do
    error = stub_method(Capturers::Subprocess, :run, failing_run(@capture, "fatal: could not read Username for 'https://github.com': terminal prompts disabled")) do
      assert_raises(Capturers::NotPublic) { Capturers::Git.new(@capture, @workdir).call }
    end

    assert_includes error.message, "git clone: the source is private or needs a sign-in"
    assert_includes error.message, "exited with status 128"
  end

  test "git clone of a missing repository is not_found" do
    error = stub_method(Capturers::Subprocess, :run, failing_run(@capture, "fatal: repository 'https://example.org/x/y' not found")) do
      assert_raises(Capturers::NotFound) { Capturers::Git.new(@capture, @workdir).call }
    end

    assert_includes error.message, "the source is gone or the URL is wrong"
  end

  test "output that is not valid UTF-8 still gives the reason" do
    stub_method(Capturers::Subprocess, :run, failing_run(@capture, "remote: d\xE9sol\xE9", "fatal: repository 'https://example.org/x/y' not found")) do
      assert_raises(Capturers::NotFound) { Capturers::Git.new(@capture, @workdir).call }
    end
  end

  test "yt-dlp on a private video is not_public" do
    archive = create_archive(url: "https://www.youtube.com/watch?v=abcdefghijk")
    capture = archive.captures.create!(method_name: "video", status: "running", position: 0)

    stub_method(Capturers::Subprocess, :run, failing_run(capture, "ERROR: [youtube] abcdefghijk: Private video. Sign in if you've been granted access to this video")) do
      assert_raises(Capturers::NotPublic) { Capturers::Video.new(capture, @workdir).call }
    end
  end

  test "with a token, a GitHub repository that pwlbot cannot see is not_public, with the invite advice" do
    output = "remote: Repository not found.\nfatal: repository 'https://github.com/someone/secret.git/' not found"
    error = with_env("GITHUB_TOKEN" => "ghp_test") do
      stub_method(Github::Invitations, :accept, false) do
      stub_method(Capturers::Subprocess, :run, failing_run(@capture, output)) do
        assert_raises(Capturers::NotPublic) { Capturers::Git.new(@capture, @workdir).call }
      end
      end
    end

    assert_includes error.message, "invite pwlbot to the repository with read access"
  end

  test "with a token, a missing repository on another host stays not_found" do
    capture = create_archive(url: "https://codeberg.org/someone/gone").captures.create!(method_name: "git", status: "running", position: 0)
    error = with_env("GITHUB_TOKEN" => "ghp_test") do
      stub_method(Capturers::Subprocess, :run, failing_run(capture, "fatal: repository 'https://codeberg.org/someone/gone/' not found")) do
        assert_raises(Capturers::NotFound) { Capturers::Git.new(capture, @workdir).call }
      end
    end

    assert_includes error.message, "the source is gone or the URL is wrong"
  end

  test "with a token, a sign-in failure on a GitHub clone blames the token, not the owner" do
    output = "remote: Invalid username or token.\nfatal: Authentication failed for 'https://github.com/someone/secret.git/'"
    error = with_env("GITHUB_TOKEN" => "ghp_test") do
      stub_method(Capturers::Subprocess, :run, failing_run(@capture, output)) do
        assert_raises(Capturers::ToolFailed) { Capturers::Git.new(@capture, @workdir).call }
      end
    end

    assert_not_kind_of Capturers::NotPublic, error
    assert_includes error.message, "GitHub rejected GITHUB_TOKEN"
  end

  test "with a token, a clone that is not found accepts pwlbot's invitation and clones again" do
    calls = 0
    ok = Struct.new(:exitstatus) { def success? = exitstatus.zero? }
    run = lambda do |*command, **_options|
      if command[1] == "clone"
        calls += 1
        if calls == 1
          next Capturers::Subprocess::Result.new(status: ok.new(128), output: "remote: Repository not found.")
        end
        FileUtils.mkdir_p(File.join(@workdir, "repo.git"))
      end
      Capturers::Subprocess::Result.new(status: ok.new(128), output: "")
    end

    with_env("GITHUB_TOKEN" => "ghp_test") do
      stub_method(Github::Invitations, :accept, true) do
        stub_method(Capturers::Subprocess, :run, run) do
          Capturers::Git.new(@capture, @workdir).call
        rescue Capturers::Error
          nil # the fake git does nothing after the clone; only the retry matters here
        end
      end
    end

    assert_equal 2, calls
    assert_includes @capture.log, "accepted the invitation of pwlbot"
  end
end
