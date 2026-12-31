require "open3"

module Capturers
  # Runs one external tool: a clean environment, arguments as a list (never a shell string), a
  # timeout, and a cap on the output that is kept for the log. The environment points every proxy
  # variable at Capturers::EgressProxy. On timeout the whole process group
  # gets TERM, then KILL.
  class Subprocess
    # `output` is always valid UTF-8, so a caller can match it: a bad byte becomes U+FFFD.
    Result = Data.define(:status, :output) do
      def initialize(status:, output:) = super(status: status, output: output.scrub)

      def success?
        status&.success? == true
      end
    end

    # Environment variables that tools need. Nothing else from the worker's environment leaks in,
    # so a tool never sees a Stash secret.
    BASE_ENV = {
      "PATH" => ENV.fetch("PATH", "/usr/local/bin:/usr/bin:/bin"),
      "HOME" => ENV.fetch("CAPTURE_HOME", Dir.tmpdir),
      "LANG" => "C.UTF-8",
      "LC_ALL" => "C.UTF-8",
      "GIT_TERMINAL_PROMPT" => "0",
      "GIT_ASKPASS" => "/bin/false"
    }.freeze
    OUTPUT_CAP = 64.kilobytes
    # How often the size watch measures the work directory, in seconds.
    WATCH_INTERVAL = 1

    # `network: false` is for a tool that works on local files only: it gets no egress proxy.
    #
    # `max_dir_bytes` stops the tool when the files under `chdir` pass that many bytes, and
    # raises TooLarge. A tool that downloads (git clone) then cannot fill the disk before the
    # size check on its output.
    def self.run(*command, chdir:, timeout: Capturers.timeout, env: {}, max_dir_bytes: nil, network: true, &on_line)
      new(command, chdir: chdir, timeout: timeout, env: env, max_dir_bytes: max_dir_bytes, network: network).run(&on_line)
    end

    # Runs a tool like .run, and raises ToolFailed with its output when it exits with an error.
    def self.run!(*command, **options, &on_line)
      result = run(*command, **options, &on_line)
      return result if result.success?

      error = ToolFailed.new("#{command.first} exited with status #{result.status.exitstatus}")
      error.tool_output = result.output
      error.tool_status = result.status.exitstatus
      raise error
    end

    # The bytes of the regular files under `dir`. Links are not followed.
    def self.dir_size(dir)
      Dir.glob("**/*", ::File::FNM_DOTMATCH, base: dir).sum do |name|
        stat = ::File.lstat(::File.join(dir, name))
        stat.file? ? stat.size : 0
      rescue Errno::ENOENT
        0
      end
    end

    def initialize(command, chdir:, timeout:, env:, max_dir_bytes: nil, network: true)
      @command = command.map(&:to_s)
      @chdir = chdir
      @timeout = timeout
      # Every tool reaches the network through the egress proxy, which refuses private
      # addresses (NetworkGuard). A tool's own env can still name a proxy of its own.
      @env = BASE_ENV.merge(network ? EgressProxy.env : {}).merge(env)
      @max_dir_bytes = max_dir_bytes
    end

    def run
      output = +""
      status = nil
      Open3.popen2e(@env, *@command, chdir: @chdir, unsetenv_others: true, pgroup: true) do |stdin, out, waiter|
        stdin.close
        reader = Thread.new do
          out.each_line do |line|
            yield line if block_given?
            output << line if output.bytesize < OUTPUT_CAP
          end
        end
        watcher = watch_size(waiter) if @max_dir_bytes
        unless waiter.join(@timeout.to_f)
          kill(waiter.pid)
          reader.join(5)
          raise Capturers::Timeout, "#{@command.first} ran for more than #{@timeout.to_i} seconds"
        end
        reader.join
        # The watch measures once a second, so a tool that passed the limit and ended between
        # two measures is caught here.
        if watcher&.value || (@max_dir_bytes && self.class.dir_size(@chdir) > @max_dir_bytes)
          raise Capturers::TooLarge, "#{@command.first} wrote more than #{@max_dir_bytes} bytes, so it was stopped"
        end
        status = waiter.value
      end
      Result.new(status: status, output: output)
    rescue Errno::ENOENT
      raise Capturers::ToolFailed, "#{@command.first} is not installed"
    end

    private

    # A thread that stops the process group when the work directory passes @max_dir_bytes. Its
    # value is true when it did.
    def watch_size(waiter)
      Thread.new do
        exceeded = false
        until waiter.join(WATCH_INTERVAL)
          next unless self.class.dir_size(@chdir) > @max_dir_bytes

          exceeded = true
          kill(waiter.pid)
          break
        end
        exceeded
      end
    end

    def kill(pid)
      Process.kill("TERM", -pid)
      sleep 2
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
  end
end
