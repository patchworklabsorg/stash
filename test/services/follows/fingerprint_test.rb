require "test_helper"

# Follows::Fingerprint for a repository outside GitHub. Subprocess.run is stubbed: git does not
# run and nothing reaches the network. The GitHub side is in check_test.rb.
class Follows::FingerprintTest < ActiveSupport::TestCase
  SHA = "a" * 40
  OTHER = "b" * 40

  setup { @calls = [] }

  # Runs Fingerprint.for on `url` with a fake git. The block answers [exit status, output].
  def fingerprint(url, watch: "default", &git)
    run = lambda do |*args|
      options = args.pop
      @calls << [ args, options ]
      status, output = git.call(*args)
      Capturers::Subprocess::Result.new(status: Struct.new(:exitstatus) { def success? = exitstatus.zero? }.new(status), output: output)
    end
    stub_method(Capturers::Subprocess, :run, run) { Follows::Fingerprint.for(Follow.new(url: url, watch: watch)) }
  end

  test "the head commit, from one ls-remote with http and https only and 30 seconds at most" do
    value = fingerprint("https://codeberg.org/someone/project/src/branch/main") do
      [ 0, "warning: redirecting to https://codeberg.org/x/\nref: refs/heads/main\tHEAD\n#{SHA}\tHEAD\n#{OTHER}\trefs/pull/1/HEAD\n" ]
    end

    assert_equal "git:#{SHA}", value
    (command, options), = @calls
    assert_equal 1, @calls.size
    assert_equal %w[git ls-remote --symref https://codeberg.org/someone/project HEAD], command
    assert_equal({ "GIT_ALLOW_PROTOCOL" => "http:https" }, options[:env])
    assert_operator options[:timeout], :<=, 30
  end

  test "a gitlab.com project in a subgroup is read at its own path" do
    value = fingerprint("https://gitlab.com/group/sub/project") { [ 0, "#{SHA}\tHEAD\n" ] }

    assert_equal "git:#{SHA}", value
    assert_equal "https://gitlab.com/group/sub/project", @calls.last.first[-2]
  end

  test "no answer, no commits or output that is not UTF-8 gives no fingerprint" do
    url = "https://gitlab.com/group/project"

    assert_nil fingerprint(url) { raise Capturers::Timeout, "git ran for more than 30 seconds" }
    assert_nil fingerprint(url) { [ 128, "fatal: unable to access: The requested URL returned error: 502" ] }
    assert_nil fingerprint(url) { [ 0, "" ] }
    assert_nil fingerprint(url) { [ 0, "remote: \xFF\n" ] }
  end

  test "the probe runs behind an egress proxy of its own, which refuses a private address" do
    proxy = nil
    answer = nil
    value = fingerprint("https://intranet.example/team/app.git") do
      proxy = Capturers::EgressProxy.current
      # What git does with the proxy from its environment.
      TCPSocket.open("127.0.0.1", proxy.port) do |socket|
        socket.write("CONNECT intranet.example:443 HTTP/1.1\r\n\r\n")
        answer = socket.gets
      end
      [ 128, "fatal: unable to access: CONNECT tunnel failed, response 403" ]
    end

    assert_nil value
    assert_match(/ 403 /, answer)
    assert_match(/intranet\.example/, proxy.refusals.first)
    assert_not_same Capturers::EgressProxy.shared, proxy
  end

  # A fake git for a repository with these refs, for the calls of both kinds of follow.
  def refs_answer(refs)
    lambda do |*args|
      lines = refs.map { |name, sha| "#{sha}\t#{name}" }
      lines = lines.grep(/\tHEAD$/) if args.include?("--symref")
      [ 0, lines.join("\n") + "\n" ]
    end
  end

  REPO_REFS = { "HEAD" => SHA, "refs/heads/main" => SHA, "refs/heads/feature/x" => SHA, "refs/heads/gh-pages" => SHA,
                "refs/tags/v1" => SHA }.freeze

  # The fingerprints of a follow of each kind, after the repository's refs change by `changes`.
  def fingerprints(changes = {})
    refs = REPO_REFS.merge(changes).compact
    Follow::WATCHES.map { |watch| fingerprint("https://gitlab.com/group/project", watch: watch, &refs_answer(refs)) }
  end

  test "watch all sees a push to a feature branch, a new tag and a removed branch; default does not" do
    default, all = fingerprints
    assert_equal "git:#{SHA}", default
    assert_match(/\Arefs:\h{64}\z/, all)

    [ { "refs/heads/feature/x" => OTHER }, { "refs/tags/v2" => SHA }, { "refs/heads/feature/x" => nil } ].each do |changes|
      after_default, after_all = fingerprints(changes)
      assert_equal default, after_default, changes.inspect
      assert_not_equal all, after_all, changes.inspect
    end
  end

  test "a push to gh-pages, a bot's branch or a pull request changes neither fingerprint" do
    before = fingerprints

    assert_equal before, fingerprints("refs/heads/gh-pages" => OTHER)
    assert_equal before, fingerprints("refs/heads/dependabot/bundler/rails-8" => OTHER, "refs/heads/renovate/all" => OTHER)
    assert_equal before, fingerprints("refs/pull/1/head" => OTHER)
  end

  test "watch all asks once, and an answer cut at the output cap gives no fingerprint" do
    url = "https://gitlab.com/group/project"
    line = "#{SHA}\trefs/heads/#{"b" * 58}\n"
    lines = Capturers::Subprocess::OUTPUT_CAP / line.bytesize

    assert fingerprint(url, watch: "all") { [ 0, line * lines ] }
    assert_equal [ %W[git ls-remote #{url} HEAD refs/heads/* refs/tags/*] ], @calls.map(&:first)
    assert_nil fingerprint(url, watch: "all") { [ 0, line * (lines + 1) ] }
    assert_nil fingerprint(url, watch: "all") { [ 0, "" ] }, "no refs"
    assert_nil fingerprint(url, watch: "all") { [ 128, "fatal: 502" ] }
    assert_nil fingerprint("https://example.org/demo", watch: "all") { flunk }
  end

  test "watch all reads GitHub with the token, in the environment only, and sends it to no other host" do
    with_env("GITHUB_TOKEN" => "ghp_test") do
      assert fingerprint("https://github.com/someone/project/tree/main", watch: "all") { [ 0, "#{SHA}\tHEAD\n" ] }
      command, options = @calls.last
      assert_equal "https://github.com/someone/project.git", command[2]
      assert_equal "http.https://github.com/.extraHeader", options[:env]["GIT_CONFIG_KEY_0"]
      assert_match(/\AAuthorization: Basic /, options[:env]["GIT_CONFIG_VALUE_0"])
      assert_equal "http:https", options[:env]["GIT_ALLOW_PROTOCOL"]
      assert_no_match(/ghp_test|Authorization/, command.join(" "))

      assert fingerprint("https://gitlab.com/group/project", watch: "all") { [ 0, "#{SHA}\tHEAD\n" ] }
      assert_equal({ "GIT_ALLOW_PROTOCOL" => "http:https" }, @calls.last.last[:env])
    end
  end

  test "watch all accepts pwlbot's invitation to a private GitHub repository, and asks once more" do
    accepted = []
    accept = ->(*repo) { accepted << repo }
    url = "https://github.com/someone/project"
    not_found = [ 128, "remote: Repository not found.\nfatal: repository not found" ]

    stub_method(Github::Invitations, :accept, accept) do
      assert fingerprint(url, watch: "all") { accepted.empty? ? not_found : [ 0, "#{SHA}\tHEAD\n" ] }
      assert_equal [ %w[someone project] ], accepted
      @calls.clear
      assert_nil fingerprint(url, watch: "all") { not_found }
      assert_equal 2, @calls.size
    end
    stub_method(Github::Invitations, :accept, false) do
      @calls.clear
      assert_nil fingerprint(url, watch: "all") { not_found }
      assert_equal 1, @calls.size
    end
  end

  test "a page has no fingerprint, and git is not asked" do
    assert_nil fingerprint("https://example.org/demo") { flunk }
  end
end
