require "test_helper"

# Follows::Fingerprint for a repository outside GitHub. Subprocess.run is stubbed: git does not
# run and nothing reaches the network. The GitHub side is in check_test.rb.
class Follows::FingerprintTest < ActiveSupport::TestCase
  SHA = "a" * 40
  OTHER = "b" * 40

  setup { @calls = [] }

  # Runs Fingerprint.for on `url` with a fake git. The block answers [exit status, output].
  def fingerprint(url, &git)
    run = lambda do |*args|
      options = args.pop
      @calls << [ args, options ]
      status, output = git.call(*args)
      Capturers::Subprocess::Result.new(status: Struct.new(:exitstatus) { def success? = exitstatus.zero? }.new(status), output: output)
    end
    stub_method(Capturers::Subprocess, :run, run) { Follows::Fingerprint.for(Follow.new(url: url)) }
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

  test "a page has no fingerprint, and git is not asked" do
    assert_nil fingerprint("https://example.org/demo") { flunk }
  end
end
