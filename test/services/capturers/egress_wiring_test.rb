require "test_helper"

# Every tool must reach the network through the capture's egress proxy. No tool runs here: the
# browser and Subprocess.run are stubbed, and the tests read what the capturer would pass.
class Capturers::EgressWiringTest < ActiveSupport::TestCase
  setup do
    @workdir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  def capture_for(method_name, url)
    create_archive(url: url).captures.create!(method_name: method_name, status: "running", position: 0)
  end

  # Runs the capturer with Subprocess.run stubbed. Returns the command it ran.
  def command_of(capturer)
    command = nil
    ok = Capturers::Subprocess::Result.new(status: Struct.new(:success?, :exitstatus).new(true, 0), output: "")
    stub_method(Capturers::Subprocess, :run, ->(*args) { command = args.grep(String); ok }) do
      capturer.call
    rescue Capturers::Error
      nil
    end
    command
  end

  test "Chromium gets the egress proxy, loopback through it too, and no QUIC or bare UDP" do
    Capturers::EgressProxy.open do |proxy|
      options = nil
      stub_method(Ferrum::Browser, :new, ->(opts) { options = opts }) { Capturers::Page.new_browser }

      browser = options[:browser_options]
      assert_equal "http://127.0.0.1:#{proxy.port}", browser["proxy-server"]
      assert_equal "<-loopback>", browser["proxy-bypass-list"]
      assert browser.key?("disable-quic")
      assert_equal "disable_non_proxied_udp", browser["force-webrtc-ip-handling-policy"]
    end
  end

  test "yt-dlp and gallery-dl get the egress proxy when YTDLP_PROXY is not set" do
    Capturers::EgressProxy.open do |proxy|
      with_env("YTDLP_PROXY" => nil) do
        [ [ Capturers::Video, "video" ], [ Capturers::Gallery, "gallery" ] ].each do |klass, method_name|
          command = command_of(klass.new(capture_for(method_name, "https://example.org/v"), @workdir))

          assert_equal "http://127.0.0.1:#{proxy.port}", command[command.index("--proxy") + 1], klass.name
        end
      end
    end
  end

  test "YTDLP_PROXY replaces the egress proxy for yt-dlp" do
    with_env("YTDLP_PROXY" => "http://outside.example:8080") do
      command = command_of(Capturers::Video.new(capture_for("video", "https://example.org/v"), @workdir))

      assert_equal "http://outside.example:8080", command[command.index("--proxy") + 1]
    end
  end

  test "the LibreOffice profile blocks linked content and macros and points at the egress proxy" do
    Capturers::EgressProxy.open do |proxy|
      document = Capturers::Document.new(capture_for("document", "https://example.org/a.docx"), @workdir)

      profile = document.send(:write_office_profile)
      xml = File.read(File.join(@workdir, "office-profile/user/registrymodifications.xcu"))

      assert_equal "file://#{File.join(@workdir, "office-profile")}", profile
      assert_match %r{oor:name="BlockUntrustedRefererLinks"[^>]*><value>true</value>}, xml
      assert_match %r{oor:name="DisableMacrosExecution"[^>]*><value>true</value>}, xml
      assert_match %r{oor:name="ooInetHTTPSProxyPort"[^>]*><value>#{proxy.port}</value>}, xml
      assert_match %r{oor:name="ooInetNoProxy"[^>]*><value></value>}, xml
    end
  end

  def with_env(values)
    before = values.keys.to_h { |key| [ key, ENV[key] ] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    before.each { |key, value| ENV[key] = value }
  end
end
