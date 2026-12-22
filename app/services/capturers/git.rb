module Capturers
  # A git repository: a mirror clone, packed into one bundle file (original), plus the list of
  # refs (metadata). It also keeps the files of the default branch, so a reviewer can read the
  # code without git: a zip of the tree at HEAD (rendition) and the list of its files (metadata).
  #
  # The zip holds the files as committed. Git LFS files are downloaded and put in place of their
  # pointer files. Submodules are fetched at the commit the tree records and put in at their
  # paths, one level deep. A part that cannot be fetched stays out of the zip, with the reason in
  # files.txt; the capture still succeeds.
  #
  # The archived repository is untrusted. Its .gitmodules, .gitattributes, .lfsconfig, LFS
  # pointers and file names all come from whoever made it, so:
  #   - git runs with prompts off and may use http and https only (GIT_ALLOW_PROTOCOL), and
  #     every connection goes through the egress proxy, which refuses private addresses.
  #   - The GitHub token goes to the clone of a github.com repository only (GithubToken): never
  #     to a submodule fetch or another host.
  #   - LFS objects come from the LFS endpoint of the clone URL (GitLfs), never one a .lfsconfig
  #     names, and each one must match its hash.
  #   - Every step has the time left in the capture and a size watch on the work directory. The
  #     work directory never passes WORKDIR_FACTOR times CAPTURE_MAX_BYTES, and the zip never
  #     passes CAPTURE_MAX_BYTES or MAX_ZIP_ENTRIES.
  #
  # An empty repository has no commits, so it gets the refs only.
  class Git < Base
    # The protocols git may use. Never file://, ssh or ext:: from a URL or a .gitmodules.
    GIT_ENV = { "GIT_ALLOW_PROTOCOL" => "http:https" }.freeze
    # The repository's .gitattributes cannot drop files from the zip or change their bytes:
    # info/attributes wins over it.
    NEUTRAL_ATTRIBUTES = "* -export-ignore -export-subst -text -crlf -eol -ident -filter -working-tree-encoding\n".freeze
    MAX_SUBMODULES = 20
    # A tree that reuses its subtrees can name millions of paths in a few kilobytes. Past this
    # many entries the zip is left out: listing it would take the worker's memory.
    MAX_ZIP_ENTRIES = 200_000
    # The clone, the bundle, the zip and the LFS objects together.
    WORKDIR_FACTOR = 4
    # Seconds a step needs at least. With less time left, an optional step is skipped.
    MIN_STEP_SECONDS = 10
    # Path segments that start a page inside a GitLab project, in the old URL form without "/-/".
    GITLAB_ROUTES = %w[tree blob raw commits commit issues merge_requests tags branches releases wikis pipelines].freeze
    MAX_GITLAB_PROBES = 4
    # A pointer file, as the LFS spec writes it: the version line first, then the keys in order,
    # with optional ext- lines before the oid. Old pointers name hawser in the version.
    LFS_POINTER = %r{\Aversion https://(?:git-lfs|hawser)\.github\.com/spec/v1\n(?:ext-[^\n]*\n)*oid sha256:(\h{64})\nsize (\d+)\n\z}
    # The spec keeps pointer files under 1024 bytes.
    LFS_POINTER_MAX_BYTES = 1024

    # The tests swap this (stub_method).
    def self.max_zip_entries = MAX_ZIP_ENTRIES

    def call
      @deadline = Time.current + Capturers.timeout
      log("git: cloning #{clone_url}")
      github = clone_url.start_with?(GithubToken::GIT_URL)
      with_token = github && GithubToken.value.present?
      not_public = [ /Authentication failed/i, /could not read Username/i, /Permission denied/i, /authentication required/i ]
      not_found = [ /Repository not found/i, /not found/i, /does not exist/i ]
      # With a token, GitHub answers "Repository not found" for a private repository that pwlbot
      # cannot read, as the API answers 404. The owner is the one to ask. A sign-in failure means
      # the token itself is bad (expired or revoked), even for a public repository: that is for
      # the operators, not the owner.
      not_public, not_found = not_found, [] if with_token
      accepted = false
      begin
        classify_tool_failure("git clone", not_public: not_public, not_found: not_found,
                                           advice: github ? GithubToken.advice : PUBLIC_ADVICE) do
          git!("clone", "--mirror", "--quiet", clone_url, "repo.git", max_dir_bytes: Capturers.max_bytes, token: with_token)
        end
      rescue NotPublic
        # pwlbot may have an invitation that it has not accepted yet (::Github::Invitations).
        raise unless with_token && !accepted && ::Github::Invitations.accept(*Router.github_repo(url))

        accepted = true
        log("git: accepted the invitation of #{GithubToken::BOT}; cloning again")
        FileUtils.rm_rf(path("repo.git"))
        retry
      rescue ToolFailed => e
        raise unless with_token && e.tool_output.to_s.last(4.kilobytes).match?(/Authentication failed|Invalid username or (password|token)/i)

        raise ToolFailed, "GitHub rejected GITHUB_TOKEN. Fix the token in the env file, then run the archive again."
      end
      head = begin
        git!("-C", "repo.git", "symbolic-ref", "HEAD").output.strip
      rescue ToolFailed
        "(none)"
      end
      refs = read_refs
      ::File.write(path("refs.txt"), "HEAD -> #{head}\n#{refs}")

      outputs = []
      if refs.empty?
        log("git: the repository has no commits, so there is no bundle and there are no files to keep")
      else
        git!("-C", "repo.git", "bundle", "create", "../repo.bundle", "--all", max_dir_bytes: disk_limit)
        outputs << output("original", "repo.bundle", content_type: "application/x-git-bundle", filename: "#{repo_name}.bundle")
      end
      outputs << output("metadata", "refs.txt", content_type: "text/plain")
      outputs.concat(source_outputs) unless refs.empty?
      FileUtils.rm_rf(path("repo.git"))
      outputs
    end

    private

    # Runs git with the protocol rule, the time left in the capture and, when given, a size watch.
    # `token` adds the GitHub token (GithubToken.git_env): only the clone of the repository itself
    # gets it, never a submodule fetch, so a .gitmodules cannot pull in another private repository.
    def git!(*args, max_dir_bytes: nil, token: false)
      env = token ? GIT_ENV.merge(GithubToken.git_env) : GIT_ENV
      run!("git", *args, env: env, timeout: time_left, max_dir_bytes: max_dir_bytes)
    end

    # "<sha> <ref>" lines. Read from packed-refs, not from a command, so a repository with many
    # refs is not cut at the output cap.
    def read_refs
      git!("-C", "repo.git", "pack-refs", "--all")
      packed = path("repo.git/packed-refs")
      return "" unless ::File.exist?(packed)

      ::File.foreach(packed).reject { |line| line.start_with?("#", "^") }.join
    end

    # The files at HEAD: source.zip, and files.txt read from the zip. A zip past a limit is left
    # out with a line in the log; the bundle still holds every file.
    def source_outputs
      commit = head_commit
      unless commit
        log("git: HEAD names no commit, so there are no files to keep")
        return []
      end

      # The commit this archive holds, for the timeline of a followed repository.
      capture.archive.update_column(:revision, commit)
      @root = "#{repo_name}-#{commit.first(12)}"
      archive_tree("repo.git", commit, @root, "source.zip")
      return [] unless zip_fits?("source.zip")

      # LFS first: the pointer files to fill are the repository's own, not a submodule's.
      notes = add_lfs_files + add_submodules(commit)
      return [] unless zip_fits?("source.zip")

      write_file_list(commit, notes)
      [
        output("rendition", "source.zip", content_type: "application/zip", filename: "#{@root}.zip"),
        output("metadata", "files.txt", content_type: "text/plain")
      ]
    rescue TooLarge, Timeout, Zip::Error => e
      log("git: the zip of the files was left out (#{e.message}); the bundle still holds the files")
      []
    end

    # Writes a zip of `commit` in `gitdir`, with every path under `prefix`. The zip may grow by
    # CAPTURE_MAX_BYTES at most.
    def archive_tree(gitdir, commit, prefix, zip_name)
      FileUtils.mkdir_p(path("#{gitdir}/info"))
      ::File.write(path("#{gitdir}/info/attributes"), NEUTRAL_ATTRIBUTES)
      git!("-C", gitdir, "archive", "--format=zip", "--prefix=#{prefix}/", "--output=../#{zip_name}", commit,
           max_dir_bytes: [ Subprocess.dir_size(workdir) + Capturers.max_bytes, disk_limit ].min)
    end

    # True when the zip is under the size limit and the entry limit. Logs why when it is not.
    def zip_fits?(zip_name)
      size = ::File.size(path(zip_name))
      if size > Capturers.max_bytes
        log("git: #{zip_name} is #{size} bytes, past the limit of #{Capturers.max_bytes}; the bundle still holds the files")
        return false
      end
      count = zip_entry_count(path(zip_name))
      if count.nil? || count > self.class.max_zip_entries
        log("git: #{zip_name} has #{count || "an unknown number of"} entries, past the limit of #{self.class.max_zip_entries}; " \
            "the bundle still holds the files")
        return false
      end
      true
    end

    # The entry count from the zip's end record, read without loading the central directory.
    # Zip64 when the classic record says 0xFFFF. nil when the file is not a zip it can read.
    def zip_entry_count(file)
      ::File.open(file, "rb") do |io|
        tail_size = [ io.size, 65_535 + 22 + 20 ].min
        io.seek(-tail_size, IO::SEEK_END)
        tail = io.read
        at = tail.rindex("PK\x05\x06".b) or return nil
        count = tail.byteslice(at + 10, 2).unpack1("v")
        return count unless count == 0xFFFF

        locator = tail.rindex("PK\x06\x07".b) or return nil
        io.seek(tail.byteslice(locator + 8, 8).unpack1("Q<"))
        record = io.read(56)
        record&.start_with?("PK\x06\x06".b) ? record.byteslice(32, 8).unpack1("Q<") : nil
      end
    end

    # The commit, the notes, then one line per file in the zip: its size in bytes and its path.
    # A name with a control character is written escaped, so it cannot add a line.
    def write_file_list(commit, notes)
      ::File.open(path("files.txt"), "w") do |list|
        list.puts("commit #{commit}")
        notes.each { |note| list.puts(note) }
        list.puts
        Zip::File.open(path("source.zip")) do |zip|
          zip.each do |entry|
            next if entry.directory?

            list.puts(format("%10d  %s", entry.size, one_line(entry.name)))
          end
        end
      end
    end

    def one_line(text)
      text = text.to_s
      text.match?(/[[:cntrl:]]/) || !text.valid_encoding? ? text.dump : text
    end

    # The commit HEAD points to, or nil.
    def head_commit
      git!("-C", "repo.git", "rev-parse", "--verify", "--quiet", "HEAD^{commit}").output.strip.presence
    rescue ToolFailed
      nil
    end

    # --- Git LFS ---

    # Downloads the LFS objects of the pointer files in the zip and puts each one in place of
    # its pointer, with the pointer's file mode. A pointer whose object did not come stays as it
    # is. Returns the note for files.txt.
    def add_lfs_files
      pointers = lfs_pointers
      return [] if pointers.empty?

      objects = {}
      begin
        raise Timeout, "too little time left in the capture" if time_left < MIN_STEP_SECONDS

        FileUtils.mkdir_p(path("lfs"))
        wanted = pointers.values.to_h
        budget = [ Capturers.max_bytes - ::File.size(path("source.zip")), disk_limit - Subprocess.dir_size(workdir) ].min
        objects = GitLfs.new(clone_url, path("lfs"), log: method(:log), deadline: @deadline).fetch(wanted, max_bytes: budget)
      rescue Error, *Download::NETWORK_ERRORS, JSON::ParserError, TypeError, NoMethodError => e
        # LFS is optional, and its server is untrusted: no answer from it fails the capture.
        log("git: the LFS download failed (#{e.message}); the zip keeps the pointer files it could not fill")
      end

      filled = 0
      Zip::File.open(path("source.zip")) do |zip|
        pointers.each do |name, (oid, _size)|
          next unless objects[oid]

          perms = zip.find_entry(name)&.unix_perms
          zip.replace(name, objects[oid])
          zip.find_entry(name).unix_perms = perms if perms
          filled += 1
        end
      end
      FileUtils.rm_rf(path("lfs"))
      [ "lfs #{filled} of #{pointers.size} files fetched#{", the others are pointer files" if filled < pointers.size}" ]
    end

    # { "path in the zip" => [oid, size] } for each LFS pointer file in the zip.
    def lfs_pointers
      Zip::File.open(path("source.zip")) do |zip|
        zip.each_with_object({}) do |entry, pointers|
          next unless entry.file? && entry.size <= LFS_POINTER_MAX_BYTES

          # entry.size comes from the zip header, so the read has its own limit.
          content = entry.get_input_stream { |input| input.read(LFS_POINTER_MAX_BYTES + 1) }.to_s.b
          next if content.bytesize > LFS_POINTER_MAX_BYTES

          match = content.match(LFS_POINTER)
          pointers[entry.name] = [ match[1], match[2].to_i ] if match
        end
      end
    end

    # --- Submodules ---

    # Puts each submodule of `commit` in the zip at its path. Returns one note per submodule.
    def add_submodules(commit)
      submodules = submodules_at(commit)
      stopped = nil
      submodules.each_with_index.map do |submodule, index|
        result =
          if stopped then "skipped, #{stopped}"
          elsif index >= MAX_SUBMODULES then "skipped, past the limit of #{MAX_SUBMODULES} submodules"
          else
            add_submodule(submodule, index).tap do
              stopped = "the zip reached the size limit" if ::File.size(path("source.zip")) > Capturers.max_bytes
            end
          end
        "submodule #{one_line(submodule[:path])} #{submodule[:commit]} #{one_line(submodule[:url])}: #{result}"
      end
    end

    # [{ path:, url:, commit: }] for each submodule that .gitmodules names and the tree records.
    def submodules_at(commit)
      return [] unless zip_entry?("#{@root}/.gitmodules")

      config = begin
        git!("-C", "repo.git", "config", "--blob", "#{commit}:.gitmodules", "--get-regexp", "^submodule\\..*\\.(path|url)$").output
      rescue ToolFailed
        return []
      end

      entries = Hash.new { |hash, name| hash[name] = {} }
      config.each_line do |line|
        match = line.chomp.match(/\Asubmodule\.(.+)\.(path|url) (.+)\z/) or next
        entries[match[1]][match[2].to_sym] = match[3]
      end

      entries.values.filter_map do |entry|
        next unless entry[:path] && entry[:url] && safe_path?(entry[:path])

        tree = git!("-C", "repo.git", "ls-tree", commit, "--", entry[:path]).output
        sha = tree[/\A160000 commit (\h{40,64})\t/, 1] or next
        { path: entry[:path].chomp("/"), url: entry[:url], commit: sha }
      end
    end

    # Fetches one submodule at its commit and adds its files to the zip. Returns the result.
    def add_submodule(submodule, index)
      url = submodule_url(submodule[:url])
      return "skipped, not an http or https URL" unless url
      return "skipped, too little time left in the capture" if time_left < MIN_STEP_SECONDS

      gitdir = "submodule-#{index}.git"
      zip_name = "submodule-#{index}.zip"
      git!("init", "--bare", "--quiet", gitdir)
      limit = [ Subprocess.dir_size(workdir) + Capturers.max_bytes, disk_limit ].min
      begin
        git!("-C", gitdir, "fetch", "--quiet", "--depth=1", url, submodule[:commit], max_dir_bytes: limit)
      rescue ToolFailed
        # A host that does not serve a commit by its id: fetch the branches and the tags.
        return "skipped, too little time left in the capture" if time_left < MIN_STEP_SECONDS

        git!("-C", gitdir, "fetch", "--quiet", url, "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*", max_dir_bytes: limit)
      end
      archive_tree(gitdir, submodule[:commit], "#{@root}/#{submodule[:path]}", zip_name)
      count = zip_entry_count(path(zip_name)).to_i
      main_count = zip_entry_count(path("source.zip")).to_i
      return "skipped, it would pass the limit of #{self.class.max_zip_entries} entries" if count + main_count > self.class.max_zip_entries
      if ::File.size(path(zip_name)) + ::File.size(path("source.zip")) > Capturers.max_bytes
        return "skipped, it would pass the size limit of #{Capturers.max_bytes} bytes"
      end

      merge_zip(zip_name)
      "included"
    rescue Error, Zip::Error => e
      "skipped, #{one_line(e.message)}"
    ensure
      FileUtils.rm_rf([ path("submodule-#{index}.git"), path("submodule-#{index}.zip") ])
    end

    # The URL to fetch a submodule from, or nil. A relative URL is read against the clone URL, as
    # git does. An scp-style or ssh URL becomes https on the same host, because the archiver has
    # no SSH key and the source is public. The egress proxy still checks the host.
    def submodule_url(raw)
      candidate =
        if raw.start_with?("./", "../")
          relative_url(raw)
        elsif raw.start_with?("ssh://")
          ssh = URI.parse(raw)
          ssh.host.present? ? "https://#{ssh.host}#{ssh.path}" : nil
        elsif (match = raw.match(%r{\A[\w.-]+@([\w.-]+):(?!//)(.+)\z}))
          "https://#{match[1]}/#{match[2].delete_prefix("/")}"
        else
          raw
        end
      uri = URI.parse(candidate.to_s)
      uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? ? uri.to_s : nil
    rescue URI::InvalidURIError
      nil
    end

    def relative_url(raw)
      base = clone_url.chomp("/")
      rest = raw
      while rest.start_with?("./", "../")
        base = base.sub(%r{/[^/]*\z}, "") if rest.start_with?("../")
        rest = rest.sub(%r{\A\.\.?/}, "")
      end
      "#{base}/#{rest}"
    end

    # A path from .gitmodules goes into the zip, so it must stay inside the zip's root.
    def safe_path?(value)
      segments = value.split("/")
      !value.start_with?("/") && segments.reject(&:empty?).any? && segments.none? { |segment| %w[. ..].include?(segment) } &&
        !value.match?(/[[:cntrl:]\\]/)
    end

    # Copies the files of a submodule's zip into source.zip, with their file modes. A symbolic
    # link becomes a small file that holds its target. rubyzip writes each file inflated to a
    # temporary file first, so all of them together may take the disk that is left and no more,
    # counted as they are read: the sizes in the zip headers do not bound it. Past that, source.zip
    # stays as it was. (Zip::File.open with a block would commit the half of it that was copied.)
    def merge_zip(zip_name)
      budget = left = disk_limit - Subprocess.dir_size(workdir)
      main = Zip::File.open(path("source.zip"))
      Zip::File.open(path(zip_name)) do |part|
        part.each do |entry|
          next if entry.directory?

          main.get_output_stream(entry.name, permissions: entry.unix_perms) do |out|
            left -= entry.get_input_stream { |input| IO.copy_stream(input, out, [ left, 0 ].max + 1) }
          end
          raise TooLarge, "its files inflate past the #{budget} bytes left" if left.negative?
        end
      end
      main.commit
    ensure
      main&.each(&:clean_up)
    end

    def zip_entry?(name)
      Zip::File.open(path("source.zip")) { |zip| zip.find_entry(name).present? }
    end

    def time_left
      [ (@deadline - Time.current).to_i, 1 ].max
    end

    def disk_limit
      Capturers.max_bytes * WORKDIR_FACTOR
    end

    # --- The clone URL ---

    def clone_url
      @clone_url ||= clone_url_for(url)
    end

    # github.com/o/r/tree/main/x clones github.com/o/r. A GitLab path stops at "/-/", so a project
    # in a subgroup keeps the subgroup. Before that, a segment that ends in .git ends the path, so
    # example.org/scm/team/app.git keeps all three. On gitlab.com without "/-/", a longer path can
    # be a project in a subgroup or a page in a project, so git asks the host, longest path first.
    # Any other URL clones its first two segments: codeberg.org/o/r/src/branch/main clones
    # codeberg.org/o/r.
    def clone_url_for(url)
      if (owner_repo = Router.github_repo(url))
        return "https://github.com/#{owner_repo.join("/")}.git"
      end

      uri = URI.parse(url)
      uri.query = nil
      uri.fragment = nil
      candidates = repo_path_candidates(uri, uri.path.split("/").reject(&:empty?))
      urls = candidates.map { |segments| uri.dup.tap { |candidate| candidate.path = "/" + segments.join("/") }.to_s }
      urls[0...-1].find { |candidate| repository?(candidate) } || urls.last
    end

    # The paths that can be the repository, longest first. The last one is the fallback.
    def repo_path_candidates(uri, segments)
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

    # True when git finds a repository at `candidate`, false when the host says there is none.
    # Any other failure (a timeout, a 5xx, a refusal) raises, so a probe that did not get an
    # answer never makes the capture clone a shorter path, which is a different repository.
    def repository?(candidate)
      run!("git", "ls-remote", "--quiet", candidate, "HEAD", env: GIT_ENV, timeout: [ time_left, 30 ].min)
      true
    rescue ToolFailed => e
      return false if e.tool_output.to_s.match?(
        /could not read Username|Authentication failed|not found|could not be found|does not appear to be a git repository|error: 40[134]/i
      )

      raise ToolFailed, "git ls-remote could not tell if #{candidate} is a repository (#{e.message})"
    end

    def repo_name
      ::File.basename(URI.parse(clone_url).path, ".git").presence || "repo"
    end
  end
end
