require "test_helper"

class StatusReports::ToolsTest < ActiveSupport::TestCase
  OUTPUTS = {
    "/opt/chromium" => "[1222/101010.123:ERROR:x.cc] no dbus\nChromium 143.0.7499.40 built on Debian GNU/Linux 13\n",
    "yt-dlp" => "2026.12.10.232345.dev0\n"
  }.freeze

  test "reads each version, and says which tool gave none" do
    run = lambda do |command, *|
      raise Capturers::ToolFailed, "#{command} is not installed" unless OUTPUTS.key?(command)

      Capturers::Subprocess::Result.new(status: nil, output: OUTPUTS.fetch(command))
    end

    tools = stub_method(Capturers::Subprocess, :run!, run) do
      with_env("BROWSER_PATH" => "/opt/chromium") { StatusReports::Tools.call[:tools] }
    end

    assert_equal [
      { name: "Chromium", version: "143.0.7499.40" },
      { name: "yt-dlp", version: "2026.12.10.232345.dev0" },
      { name: "gallery-dl", error: "gallery-dl is not installed" }
    ], tools
  end
end
