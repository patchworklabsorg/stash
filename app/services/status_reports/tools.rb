module StatusReports
  # The versions of the capture tools that break when a site changes, as the worker has them.
  # yt-dlp and gallery-dl come with the image, so a new image is what updates them.
  module Tools
    TIMEOUT = 30
    # name => [command, the version in its output]
    TOOLS = {
      "Chromium" => [ -> { ENV["BROWSER_PATH"].presence || "chromium" }, /Chrom(?:e|ium)\S* (\d[\d.]+)/ ],
      "yt-dlp" => [ -> { "yt-dlp" }, /^(\d{4}\.\d{2}\.\d{2}\S*)/ ],
      "gallery-dl" => [ -> { "gallery-dl" }, /^(\d+\.\d+\S*)/ ]
    }.freeze

    def self.call
      { tools: TOOLS.map { |name, (command, pattern)| { name: name, **version(command.call, pattern) } } }
    end

    def self.version(command, pattern)
      output = Capturers::Subprocess.run!(command, "--version", chdir: Dir.tmpdir, timeout: TIMEOUT).output
      version = output.scrub[pattern, 1]
      version ? { version: version } : { error: "gave no version" }
    rescue Capturers::Error => e
      { error: e.message }
    end
    private_class_method :version
  end
end
