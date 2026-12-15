require "test_helper"

# The size watch measures a work directory. The watch itself needs a running tool, so only the
# measure is tested here.
class Capturers::SubprocessTest < ActiveSupport::TestCase
  test "dir_size counts the regular files, hidden ones too, and does not follow links" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "a/.b"))
      File.write(File.join(dir, "one"), "x" * 10)
      File.write(File.join(dir, "a/.b/two"), "y" * 5)
      File.symlink("/dev/zero", File.join(dir, "link"))

      assert_equal 15, Capturers::Subprocess.dir_size(dir)
    end
  end

  test "every tool gets the proxy variables of the current egress proxy, and an env of its own wins" do
    Capturers::EgressProxy.open do |proxy|
      env = Capturers::Subprocess.new([ "true" ], chdir: Dir.tmpdir, timeout: 1, env: { "HOME" => "/x" })
        .instance_variable_get(:@env)

      assert_equal "http://127.0.0.1:#{proxy.port}", env["HTTPS_PROXY"]
      assert_equal "http://127.0.0.1:#{proxy.port}", env["http_proxy"]
      assert_equal "/x", env["HOME"]
    end
  end
end
