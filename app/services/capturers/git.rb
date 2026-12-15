module Capturers
  # A git repository: a mirror clone, packed into one bundle file (original), plus the list of
  # refs (metadata). It also keeps the files of the default branch, so a reviewer can read the
  # code without git: a zip of the tree at HEAD (rendition) and the list of its files (metadata).
  #
  # The zip holds what a checkout holds. Git LFS files are fetched and put in place of their
  # pointer files. Submodules are fetched at the commit the tree records and put in at their
  # paths, one level deep. A part that cannot be fetched stays out of the zip, with the reason in
  # files.txt; the capture still succeeds.
  #
  # `git clone` runs with prompts off, so a private repository fails fast. Git may use http and
  # https only, so a URL in .gitmodules cannot reach a local file or run a command. Each download
  # stops when the work directory grows CAPTURE_MAX_BYTES past where it started. An empty
  # repository has no HEAD commit, so it gets the bundle and the refs only.
  class Git < Base
    # The protocols git may use. Never file://, ssh or ext:: from a URL or a .gitmodules.
    GIT_ENV = { "GIT_ALLOW_PROTOCOL" => "http:https" }.freeze
    MAX_SUBMODULES = 20
    # Seconds a submodule or LFS fetch needs at least. With less time left, it is skipped.
    MIN_FETCH_SECONDS = 10
    # Path segments that start a page inside a GitLab project, in the old URL form without "/-/".
    GITLAB_ROUTES = %w[tree blob raw commits commit issues merge_requests tags branches releases wikis pipelines].freeze
    MAX_GITLAB_PROBES = 4
    LFS_POINTER = %r{\Aversion https://git-lfs\.github\.com/spec/v1\noid sha256:(\h{64})\nsize \d+\n\z}
    LFS_POINTER_MAX_BYTES = 200

    def call
      @deadline = Time.current + Capturers.timeout
      log("git: cloning #{clone_url}")
      classify_tool_failure("git clone",
        not_public: [ /Authentication failed/i, /could not read Username/i, /Permission denied/i, /authentication required/i ],
        not_found: [ /Repository not found/i, /not found/i, /does not exist/i ]) do
        run!("git", "clone", "--mirror", "--quiet", clone_url, "repo.git", env: GIT_ENV, max_dir_bytes: Capturers.max_bytes)
      end
      run!("git", "-C", "repo.git", "bundle", "create", "../repo.bundle", "--all")
      refs = run!("git", "-C", "repo.git", "for-each-ref", "--format=%(objectname) %(refname)").output
      head = run!("git", "-C", "repo.git", "symbolic-ref", "HEAD").output.strip
      ::File.write(path("refs.txt"), "HEAD -> #{head}\n#{refs}")

      outputs = [
        output("original", "repo.bundle", content_type: "application/x-git-bundle", filename: "#{repo_name}.bundle"),
        output("metadata", "refs.txt", content_type: "text/plain")
      ]
      outputs.concat(source_outputs)
      FileUtils.rm_rf(path("repo.git"))
      outputs
    end

    private

    # The files at HEAD: source.zip, and files.txt read from the zip. A zip past the size limit is
    # left out with a line in the log; the bundle still holds every file.
    def source_outputs
      commit = head_commit
      unless commit
        log("git: the repository has no commits, so there are no files to keep")
        return []
      end

      @root = "#{repo_name}-#{commit.first(12)}"
      archive_tree("repo.git", commit, @root, "source.zip")
      # LFS first: the pointer files to fill are the repository's own, not a submodule's.
      notes = add_lfs_files(commit) + add_submodules(commit)
      size = ::File.size(path("source.zip"))
      if size > Capturers.max_bytes
        log("git: source.zip is #{size} bytes, past the limit of #{Capturers.max_bytes}; the bundle still holds the files")
        return []
      end

      write_file_list(commit, notes)
      [
        output("rendition", "source.zip", content_type: "application/zip", filename: "#{@root}.zip"),
        output("metadata", "files.txt", content_type: "text/plain")
      ]
    end

    # Writes a zip of `commit` in `gitdir`, with every path under `prefix`.
    def archive_tree(gitdir, commit, prefix, zip_name)
      # The repository's own .gitattributes can drop files from an archive (export-ignore) or
      # change their text (export-subst). info/attributes wins over it, so the zip holds every
      # file as committed.
      FileUtils.mkdir_p(path("#{gitdir}/info"))
      ::File.write(path("#{gitdir}/info/attributes"), "* -export-ignore -export-subst\n")
      run!("git", "-C", gitdir, "archive", "--format=zip", "--prefix=#{prefix}/", "--output=../#{zip_name}", commit)
    end

    # The commit, the notes, then one line per file in the zip: its size in bytes and its path.
    def write_file_list(commit, notes)
      ::File.open(path("files.txt"), "w") do |list|
        list.puts("commit #{commit}")
        notes.each { |note| list.puts(note) }
        list.puts
        Zip::File.open(path("source.zip")) do |zip|
          zip.each do |entry|
            next if entry.directory?

            list.puts(format("%10d  %s", entry.size, entry.name))
          end
        end
      end
    end

    # The commit HEAD points to, or nil for an empty repository.
    def head_commit
      run!("git", "-C", "repo.git", "rev-parse", "--verify", "--quiet", "HEAD^{commit}").output.strip.presence
    rescue ToolFailed
      nil
    end

    # --- Git LFS ---

    # Fetches the LFS objects of `commit` and puts each one in the zip in place of its pointer
    # file. A pointer whose object did not come stays as it is. Returns the note for files.txt.
    def add_lfs_files(commit)
      pointers = lfs_pointers
      return [] if pointers.empty?

      begin
        fetch_guard("LFS") do |timeout, limit|
          run!("git", "-C", "repo.git", "lfs", "fetch", "origin", commit, env: GIT_ENV, timeout: timeout, max_dir_bytes: limit)
        end
      rescue Error => e
        log("git: the LFS fetch failed (#{e.message}); the zip keeps the pointer files it could not fill")
      end

      filled = 0
      Zip::File.open(path("source.zip")) do |zip|
        pointers.each do |name, oid|
          object = path("repo.git/lfs/objects/#{oid[0, 2]}/#{oid[2, 2]}/#{oid}")
          next unless ::File.file?(object)

          zip.replace(name, object)
          filled += 1
        end
      end
      [ "lfs #{filled} of #{pointers.size} files fetched#{", the others are pointer files" if filled < pointers.size}" ]
    end

    # { "path in the zip" => "sha256 oid" } for each LFS pointer file in the zip.
    def lfs_pointers
      Zip::File.open(path("source.zip")) do |zip|
        zip.each_with_object({}) do |entry, pointers|
          next if entry.directory? || entry.size > LFS_POINTER_MAX_BYTES

          oid = entry.get_input_stream(&:read).to_s.b[LFS_POINTER, 1]
          pointers[entry.name] = oid if oid
        end
      end
    end

    # --- Submodules ---

    # Puts each submodule of `commit` in the zip at its path. Returns one note per submodule.
    def add_submodules(commit)
      submodules_at(commit).each_with_index.map do |submodule, index|
        result =
          if index >= MAX_SUBMODULES
            "skipped, past the limit of #{MAX_SUBMODULES} submodules"
          else
            add_submodule(submodule, index)
          end
        "submodule #{submodule[:path]} #{submodule[:commit]} #{submodule[:url]}: #{result}"
      end
    end

    # [{ path:, url:, commit: }] for each submodule that .gitmodules names and the tree records.
    def submodules_at(commit)
      return [] unless zip_entry?("#{@root}/.gitmodules")

      config = begin
        run!("git", "-C", "repo.git", "config", "--blob", "#{commit}:.gitmodules",
             "--get-regexp", "^submodule\\..*\\.(path|url)$").output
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

        tree = run!("git", "-C", "repo.git", "ls-tree", commit, "--", entry[:path]).output
        sha = tree[/\A160000 commit (\h{40,64})\t/, 1] or next
        { path: entry[:path].chomp("/"), url: entry[:url], commit: sha }
      end
    end

    # Fetches one submodule at its commit and adds its files to the zip. Returns the result.
    def add_submodule(submodule, index)
      url = submodule_url(submodule[:url])
      return "skipped, not an http or https URL" unless url

      gitdir = "submodule-#{index}.git"
      zip_name = "submodule-#{index}.zip"
      run!("git", "init", "--bare", "--quiet", gitdir)
      fetch_guard("submodule #{submodule[:path]}") do |timeout, limit|
        run!("git", "-C", gitdir, "fetch", "--quiet", "--depth=1", url, submodule[:commit],
             env: GIT_ENV, timeout: timeout, max_dir_bytes: limit)
      rescue ToolFailed
        # A host that does not serve a commit by its id: fetch the branches and the tags.
        run!("git", "-C", gitdir, "fetch", "--quiet", url, "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*",
             env: GIT_ENV, timeout: timeout, max_dir_bytes: limit)
      end
      archive_tree(gitdir, submodule[:commit], "#{@root}/#{submodule[:path]}", zip_name)
      merge_zip(zip_name)
      "included"
    rescue Error => e
      "skipped, #{e.message}"
    ensure
      FileUtils.rm_rf([ path("submodule-#{index}.git"), path("submodule-#{index}.zip") ])
    end

    # The URL to fetch a submodule from, or nil. A relative URL is read against the clone URL, as
    # git does. An scp-style or ssh URL becomes https on the same host, because the archiver has
    # no SSH key and the source is public.
    def submodule_url(raw)
      candidate =
        if raw.start_with?("./", "../")
          base = clone_url.chomp("/")
          rest = raw
          while rest.start_with?("./", "../")
            base = base.sub(%r{/[^/]*\z}, "") if rest.start_with?("../")
            rest = rest.sub(%r{\A\.\.?/}, "")
          end
          "#{base}/#{rest}"
        elsif (match = raw.match(%r{\A(?:ssh://)?git@([\w.-]+)[:/](.+)\z}))
          "https://#{match[1]}/#{match[2]}"
        else
          raw
        end
      uri = URI.parse(candidate)
      uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? ? uri.to_s : nil
    rescue URI::InvalidURIError
      nil
    end

    # A path from .gitmodules goes into the zip, so it must stay inside the zip's root.
    def safe_path?(value)
      segments = value.split("/")
      !value.start_with?("/") && segments.reject(&:empty?).any? && segments.none? { |segment| %w[. ..].include?(segment) } &&
        !value.match?(/[[:cntrl:]\\]/)
    end

    def merge_zip(zip_name)
      Zip::File.open(path("source.zip")) do |main|
        Zip::File.open(path(zip_name)) do |part|
          part.each do |entry|
            next if entry.directory?

            main.get_output_stream(entry.name) { |out| entry.get_input_stream { |input| IO.copy_stream(input, out) } }
          end
        end
      end
    end

    def zip_entry?(name)
      Zip::File.open(path("source.zip")) { |zip| zip.find_entry(name).present? }
    end

    # Runs a fetch with the time left in the capture and a size limit of CAPTURE_MAX_BYTES more
    # than the work directory holds now. Raises Timeout when too little time is left.
    def fetch_guard(what)
      timeout = (@deadline - Time.current).to_i
      raise Timeout, "too little time left in the capture for the #{what} fetch" if timeout < MIN_FETCH_SECONDS

      yield timeout, Subprocess.dir_size(workdir) + Capturers.max_bytes
    end

    # --- The clone URL ---

    def clone_url
      @clone_url ||= clone_url_for(url)
    end

    # github.com/o/r/tree/main/x clones github.com/o/r. A path with a segment that ends in .git
    # clones up to that segment, so example.org/scm/team/app.git keeps all three. A GitLab path
    # stops at "/-/", so a project in a subgroup keeps the subgroup. On gitlab.com without "/-/",
    # a longer path can be a project in a subgroup or a page in a project, so git asks the host,
    # longest path first. Any other URL clones its first two segments:
    # codeberg.org/o/r/src/branch/main clones codeberg.org/o/r.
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
      if (index = segments.index { |segment| segment.end_with?(".git") })
        [ segments.first(index + 1) ]
      elsif (index = segments.index("-"))
        [ segments.first(index) ]
      elsif Router.bare_host(uri) == "gitlab.com" && segments.length > 2
        stop = [ segments.index { |segment| GITLAB_ROUTES.include?(segment) } || segments.length, 2 ].max
        stop.downto(2).first(MAX_GITLAB_PROBES).map { |length| segments.first(length) }.then do |list|
          list.last.length == 2 ? list : list + [ segments.first(2) ]
        end
      else
        [ segments.first(2) ]
      end
    end

    def repository?(candidate)
      run!("git", "ls-remote", "--quiet", candidate, "HEAD", env: GIT_ENV, timeout: 30)
      true
    rescue ToolFailed, Timeout
      false
    end

    def repo_name
      ::File.basename(URI.parse(clone_url).path, ".git").presence || "repo"
    end
  end
end
