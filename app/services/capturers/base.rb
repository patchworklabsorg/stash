module Capturers
  # What every capturer shares. A subclass implements #call and returns a list of Outputs.
  class Base
    PUBLIC_ADVICE = "Ask the owner to make it public, then run the archive again.".freeze

    attr_reader :capture, :workdir
    # The archive columns that describe the outputs, when the capturer has any (Git: the commit and
    # its history). CaptureJob puts them on the archive after it stores the outputs.
    attr_reader :archive_facts

    def initialize(capture, workdir)
      @capture = capture
      @workdir = workdir
    end

    def url
      capture.archive.url
    end

    def call
      raise NotImplementedError
    end

    private

    def log(line)
      capture.log!(line)
    end

    # Runs a tool in the work directory and logs its output. Raises ToolFailed on a non-zero exit.
    # `max_dir_bytes` stops the tool when the work directory grows past it (Subprocess.run).
    # A block gets every line of the tool's output as well, so a caller can read output past
    # Subprocess::OUTPUT_CAP (GitRemote#refs).
    def run!(*command, env: {}, timeout: Capturers.timeout, max_dir_bytes: nil, &on_line)
      log("$ #{command.map { |part| part.to_s.include?(" ") ? part.to_s.inspect : part }.join(" ")}")
      Subprocess.run!(*command, chdir: workdir, timeout: timeout, env: env, max_dir_bytes: max_dir_bytes) do |line|
        log(line)
        on_line&.call(line)
      end
    end

    # Runs the block, and when a tool fails, reads the tool's own output (never the command
    # line or the URL) for the reason: a sign-in or a share that is missing (NotPublic) or a
    # source that is gone (NotFound). Any other failure stays a ToolFailed. `tool` names the
    # tool in the message, and `advice` says what the owner can do about a NotPublic.
    def classify_tool_failure(tool, not_public:, not_found:,
                              advice: PUBLIC_ADVICE)
      yield
    rescue ToolFailed => e
      output = e.tool_output.to_s.last(4.kilobytes)
      if not_public.any? { |pattern| output.match?(pattern) }
        raise NotPublic, "#{tool}: the source is private or needs a sign-in. #{advice} (#{e.message})"
      elsif not_found.any? { |pattern| output.match?(pattern) }
        raise NotFound, "#{tool}: the source is gone or the URL is wrong. (#{e.message})"
      end

      raise
    end

    def path(name)
      ::File.join(workdir, name)
    end

    # Raises TooLarge when a file passes the size limit.
    def check_size!(file)
      size = ::File.size(file)
      raise TooLarge, "#{::File.basename(file)} is #{size} bytes; the limit is #{Capturers.max_bytes}" if size > Capturers.max_bytes

      size
    end

    def output(role, name, content_type:, filename: name)
      check_size!(path(name))
      Output.new(role: role, path: path(name), filename: filename, content_type: content_type)
    end

    def write_json(name, value)
      ::File.write(path(name), JSON.pretty_generate(value))
    end
  end
end
