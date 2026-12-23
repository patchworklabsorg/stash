module Capturers
  # The repository behind a URL, read over the network with `git ls-remote` and no clone: its
  # clone URL and its refs. Capturers::Git clones what #clone_url names, and
  # Follows::Fingerprint reads #head_commit or #refs to see a push.
  #
  # Every call goes through Subprocess, so through the egress proxy of the thread: open one
  # (EgressProxy.open) around the calls. The whole object has `timeout` seconds, and one call
  # has PROBE_TIMEOUT at most. Only #refs sends the GitHub token, and only to github.com.
  #
  # A block, when given, runs the commands in place of Subprocess.run!, with the same arguments,
  # and must pass a block of its own on to Subprocess, because #refs reads the lines of ls-remote.
  # Capturers::Git passes its own run!, which writes to the capture's log.
  class GitRemote
    # The protocols git may use. Never file://, ssh or ext:: from a URL or a .gitmodules.
    GIT_ENV = { "GIT_ALLOW_PROTOCOL" => "http:https" }.freeze
    PROBE_TIMEOUT = 30
    # Path segments that start a page inside a GitLab project, in the old URL form without "/-/".
    GITLAB_ROUTES = %w[tree blob raw commits commit issues merge_requests tags branches releases wikis pipelines].freeze
    MAX_GITLAB_PROBES = 4
    # What git says when the host has no repository at the URL that it shows without a sign-in.
    NO_REPOSITORY = /could not read Username|Authentication failed|not found|could not be found|does not appear to be a git repository|error: 40[134]/i
    # Hosts with a page that compares two commits: the path between the repository and "a...b".
    COMPARE_PATHS = {
      "github.com" => "/compare/", "gitlab.com" => "/-/compare/", "codeberg.org" => "/compare/", "gitea.com" => "/compare/"
    }.freeze

    # The page that shows the commits between two commits of the repository at `url`, or nil for a
    # host that is not in COMPARE_PATHS. It asks no host, so a page can call it: a gitlab.com
    # path that could be a subgroup counts as one.
    def self.compare_url(url, from, to)
      uri = URI.parse(url)
      host = Router.bare_host(uri)
      return nil unless COMPARE_PATHS.key?(host) && Router.kind_for(url) == "repo"

      path = path_candidates(uri).first.join("/").delete_suffix(".git")
      "https://#{host}/#{path}#{COMPARE_PATHS[host]}#{from}...#{to}"
    rescue URI::InvalidURIError
      nil
    end

    # The paths that can be the repository, longest first, as lists of segments. The last one is
    # the fallback. See #clone_url.
    def self.path_candidates(uri)
      segments = uri.path.split("/").reject(&:empty?)
      return [ segments.first(2) ] if Router.bare_host(uri) == "github.com"

      dash = segments.index("-")
      segments = segments.first(dash) if dash && dash >= 2
      if (index = segments.index { |segment| segment.end_with?(".git") })
        [ segments.first(index + 1) ]
      elsif dash && dash >= 2
        [ segments ]
      elsif Router.bare_host(uri) == "gitlab.com" && segments.length > 2
        stop = [ segments.index { |segment| GITLAB_ROUTES.include?(segment) } || segments.length, 2 ].max
        stop.downto(2).first(MAX_GITLAB_PROBES).map { |length| segments.first(length) }.then do |list|
          list.last.length == 2 ? list : list + [ segments.first(2) ]
        end
      else
        [ segments.first(2) ]
      end
    end

    def initialize(url, timeout: PROBE_TIMEOUT, &run)
      @url = url
      @deadline = Time.current + timeout
      @run = run || ->(*command, **options, &on_line) { Subprocess.run!(*command, chdir: Dir.tmpdir, **options, &on_line) }
    end

    # github.com/o/r/tree/main/x clones github.com/o/r. A GitLab path stops at "/-/", so a project
    # in a subgroup keeps the subgroup. Before that, a segment that ends in .git ends the path, so
    # example.org/scm/team/app.git keeps all three. On gitlab.com without "/-/", a longer path can
    # be a project in a subgroup or a page in a project, so git asks the host, longest path first.
    # Any other URL clones its first two segments: codeberg.org/o/r/src/branch/main clones
    # codeberg.org/o/r. A Hugging Face dataset or Space has its type in front of those two.
    def clone_url
      @clone_url ||= find_clone_url
    end

    # The commit HEAD points to (the head of the default branch), or nil for a repository with
    # no commits. Raises Capturers::Error when the host gives no answer.
    def head_commit
      # "HEAD" also matches refs that end in /HEAD (refs/pull/1/HEAD), so the name must be exact.
      ls_remote("--symref", clone_url, "HEAD")[/^(\h{40,64})\tHEAD$/, 1]
    end

    # The branches and tags (Refs) from one call, or nil when the repository names more than
    # Refs::MAX_REFS of them or more than Refs::MAX_REF_BYTES of their names: a part of the refs
    # must not look like all of them. The lines are read
    # as git writes them, not from the result, because the result stops at Subprocess::OUTPUT_CAP
    # (about 900 refs, and a tag with a message counts as two), and a repository with many branches
    # and tags passes that (#102).
    # A repository on github.com is read with pwlbot's token (GithubToken), so a private one works
    # too. Raises Capturers::Error when the host gives no answer.
    def refs
      env = clone_url.start_with?(GithubToken::GIT_URL) ? GithubToken.git_env : {}
      collector = Refs::Collector.new
      ls_remote(clone_url, "HEAD", "refs/heads/*", "refs/tags/*", env: env) { |line| collector << line.chomp }
      collector.full? ? nil : collector.refs
    end

    # The output of `git ls-remote` with `args`, at most Subprocess::OUTPUT_CAP bytes. git's
    # warnings are in it too. A block gets every line as git writes it, past that cap as well.
    # Raises ToolFailed with git's own output, or Timeout.
    def ls_remote(*args, env: {}, &on_line)
      timeout = (@deadline - Time.current).to_i.clamp(1, PROBE_TIMEOUT)
      @run.call("git", "ls-remote", *args, env: GIT_ENV.merge(env), timeout: timeout, &on_line).output.scrub
    end

    private

    def find_clone_url
      if (owner_repo = Router.github_repo(@url))
        return "https://github.com/#{owner_repo.join("/")}.git"
      end

      if (type, id = Router.hugging_face(@url))
        return "https://huggingface.co/#{"#{type}/" unless type == "models"}#{id}"
      end

      uri = URI.parse(@url)
      uri.query = nil
      uri.fragment = nil
      urls = self.class.path_candidates(uri).map do |segments|
        uri.dup.tap { |candidate| candidate.path = "/" + segments.join("/") }.to_s
      end
      urls[0...-1].find { |candidate| repository?(candidate) } || urls.last
    end

    # True when git finds a repository at `candidate`, false when the host says there is none.
    # Any other failure (a timeout, a 5xx, a refusal) raises, so a probe that did not get an
    # answer never makes the caller read a shorter path, which is a different repository.
    def repository?(candidate)
      ls_remote("--quiet", candidate, "HEAD")
      true
    rescue ToolFailed => e
      return false if e.tool_output.to_s.scrub.match?(NO_REPOSITORY)

      raise ToolFailed, "git ls-remote could not tell if #{candidate} is a repository (#{e.message})"
    end
  end
end
