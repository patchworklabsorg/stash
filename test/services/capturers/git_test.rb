require "test_helper"

# The git capturer keeps the bundle, the refs and the files at HEAD, with LFS files and
# submodules filled in. Subprocess.run is stubbed with a fake git that writes what the real one
# would: nothing runs and nothing reaches the network.
class Capturers::GitTest < ActiveSupport::TestCase
  COMMIT = "0123456789abcdef0123456789abcdef01234567".freeze
  SUB_COMMIT = "89abcdef0123456789abcdef0123456789abcdef".freeze
  ROOT = "project-0123456789ab".freeze
  LFS_CONTENT = "the real model weights\n".freeze
  LFS_OID = Digest::SHA256.hexdigest(LFS_CONTENT)
  LFS_POINTER = "version https://git-lfs.github.com/spec/v1\noid sha256:#{LFS_OID}\nsize #{LFS_CONTENT.bytesize}\n".freeze
  GITMODULES = "submodule.vendor/lib.path vendor/lib\nsubmodule.vendor/lib.url ../lib.git\n".freeze

  setup do
    @workdir = Dir.mktmpdir
    @capture = capture_for("https://github.com/someone/project")
    @commands = []
    @options = []
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  def capture_for(url)
    create_archive(url: url).captures.create!(method_name: "git", status: "running", position: 0)
  end

  # `lfs`: whether the LFS download brings the object.
  def run_git(capture = @capture, lfs: true, **options)
    lfs_client = Object.new
    workdir = @workdir
    lfs_client.define_singleton_method(:fetch) do |wanted, max_bytes:|
      raise Capturers::ToolFailed, "the LFS server answered 500" unless lfs

      wanted.keys.to_h { |oid| [ oid, File.join(workdir, "lfs", oid).tap { |file| File.write(file, LFS_CONTENT) } ] }
    end
    stub_method(Capturers::GitLfs, :new, lfs_client) do
      stub_method(Capturers::Subprocess, :run, fake_git(**options)) do
        git = Capturers::Git.new(capture, @workdir)
        # As CaptureJob does after it stores the files.
        git.call.tap { capture.archive.update_columns(git.archive_facts) }
      end
    end
  end

  def file_list
    File.read(File.join(@workdir, "files.txt"))
  end

  def stub_const_entries(limit, &)
    stub_method(Capturers::Git, :max_zip_entries, limit, &)
  end

  def zip_files
    Zip::File.open(File.join(@workdir, "source.zip")) do |zip|
      zip.reject(&:directory?).to_h { |entry| [ entry.name, entry.get_input_stream.read ] }
    end
  end

  # One entry for the fake zip, with its file mode.
  def zip_entry(file, name, mode = nil)
    Zip::Entry.new(file, name).tap { |entry| entry.unix_perms = mode }
  end

  # Overwrites the uncompressed size of an entry in its local header and in the central directory.
  def claim_size(file, name, size)
    data = File.binread(file)
    { "PK\x03\x04".b => [ 22, 30 ], "PK\x01\x02".b => [ 24, 46 ] }.each do |signature, (size_at, name_at)|
      at = -1
      at = data.index(signature, at + 1) until data.byteslice(at + name_at, name.bytesize) == name.b && at >= 0
      data[at + size_at, 4] = [ size ].pack("V")
    end
    File.binwrite(file, data)
  end

  # rubyzip checks the size in the header too. Off, only Stash's own limits are left.
  def without_rubyzip_size_check
    Zip.validate_entry_sizes = false
    yield
  ensure
    Zip.validate_entry_sizes = true
  end

  # A fake git.
  #   head        the commit rev-parse answers, or nil for an empty repository
  #   files       the files at HEAD, by path
  #   gitmodules  what `git config --blob` answers, or nil when it fails
  #   probe_error what ls-remote says for a URL not in `repos`, other than "not a repository"
  #   submodule   :by_id (fetch by commit works), :branches (only the second fetch works) or :none
  #   repos       the URLs ls-remote finds
  #   claimed_sizes  the size the zip headers give for a file, by path, when it is not the real one
  #   ancestor    the exit status of merge-base --is-ancestor, or an error to raise
  #   branch      the ref HEAD names
  #   refs        whether the repository has refs
  #   shallow     whether the clone is shallow
  def fake_git(head: COMMIT, files: { "README.md" => "# Project\n", "lib/main.rb" => "puts 1\n" },
               gitmodules: nil, submodule: :by_id, repos: [], probe_error: nil, modes: {}, sub_modes: {},
               sub_files: { "lib.c" => "int x;\n" }, claimed_sizes: {},
               ancestor: 0, ancestor_output: "", branch: "refs/heads/main", refs: head, shallow: false)
    ok = Struct.new(:exitstatus) { def success? = exitstatus.zero? }
    lambda do |*args|
      options = args.last.is_a?(Hash) ? args.pop : {}
      @commands << args
      @options << options
      output = ""
      status = 0
      case args
      in [ "git", "clone", *, "repo.git" ]
        FileUtils.mkdir_p(File.join(@workdir, "repo.git"))
        FileUtils.touch(File.join(@workdir, "repo.git/shallow")) if shallow
      in [ "git", "ls-remote", _, url, _ ]
        if repos.include?(url) then nil
        elsif probe_error then output, status = probe_error, 128
        else output, status = "fatal: could not read Username for 'https://gitlab.com'", 128
        end
      in [ "git", "init", "--bare", _, dir ] then FileUtils.mkdir_p(File.join(@workdir, dir))
      in [ "git", "-C", _, "bundle", * ] then File.write(File.join(@workdir, "repo.bundle"), "bundle")
      in [ "git", "-C", _, "pack-refs", * ]
        File.write(File.join(@workdir, "repo.git/packed-refs"), "# pack-refs with: peeled\n#{COMMIT} refs/heads/main\n^#{SUB_COMMIT}\n") if refs
      in [ "git", "-C", _, "symbolic-ref", * ] then output = "#{branch}\n"
      in [ "git", "--no-replace-objects", "-C", _, "merge-base", "--is-ancestor", _, _ ]
        raise ancestor if ancestor.is_a?(Exception)

        output, status = ancestor_output, ancestor
      in [ "git", "-C", _, "rev-parse", * ] then head ? output = "#{head}\n" : status = 1
      in [ "git", "-C", _, "config", "--blob", * ] then gitmodules ? output = gitmodules : status = 1
      in [ "git", "-C", _, "ls-tree", _, "--", path ]
        # The real tree has the raw bytes, so git does not find a path with a replacement character.
        output = "160000 commit #{SUB_COMMIT}\t#{path}\n" unless path.include?("\uFFFD")
      in [ "git", "-C", _, "fetch", "--quiet", "--depth=1", * ] then status = submodule == :by_id ? 0 : 128
      in [ "git", "-C", _, "fetch", * ] then status = submodule == :none ? 128 : 0
      in [ "git", "-C", gitdir, "archive", _, prefix, output_option, _ ]
        @attributes ||= {}
        @attributes[gitdir] = File.read(File.join(@workdir, gitdir, "info/attributes"))
        root = prefix.delete_prefix("--prefix=")
        tree = gitdir == "repo.git" ? files : sub_files
        # A lambda gives each submodule clone its own tree, so a test can tell them apart.
        tree = tree.call(gitdir) if tree.respond_to?(:call)
        target = File.expand_path(output_option.delete_prefix("--output="), File.join(@workdir, gitdir))
        # Zip::OutputStream, not Zip::File#get_output_stream: rubyzip names a temporary file after
        # the base name of the entry, so a name past the file system's limit cannot be written
        # that way at all. The real git archive has no such limit (#100).
        Zip::OutputStream.open(target) do |zip|
          zip.put_next_entry(zip_entry(target, root, 0o755))
          tree.each do |name, content|
            zip.put_next_entry(zip_entry(target, "#{root}#{name}", (gitdir == "repo.git" ? modes : sub_modes)[name]))
            zip.write(content)
          end
        end
        claimed_sizes.each { |name, size| claim_size(target, "#{root}#{name}", size) if tree.key?(name) }
      end
      Capturers::Subprocess::Result.new(status: ok.new(status), output: output)
    end
  end

  test "keeps the bundle, the refs, a zip of the files at HEAD and the file list" do
    outputs = run_git

    assert_equal [ %w[original project.bundle], %w[metadata refs.txt], %W[rendition #{ROOT}.zip], %w[metadata files.txt] ],
                 outputs.map { |o| [ o.role, o.filename ] }
    assert_equal "application/zip", outputs.find { |o| o.role == "rendition" }.content_type
    assert_includes @commands, [ "git", "-C", "repo.git", "archive", "--format=zip", "--prefix=#{ROOT}/",
                                 "--output=../source.zip", COMMIT ]

    assert_equal "commit #{COMMIT}", file_list.lines.first.chomp
    assert_includes file_list.lines.map(&:chomp), format("%10d  %s", 10, "#{ROOT}/README.md")
    assert_includes file_list, "#{ROOT}/lib/main.rb"
    assert_not_includes file_list, "#{ROOT}/\n", "directories are not listed"
    assert_not File.exist?(File.join(@workdir, "repo.git")), "the clone is removed"
    assert_equal COMMIT, @capture.archive.reload.revision, "the archive keeps the commit, for the timeline"
  end

  test "git may use http and https only, and the clone has a size watch" do
    run_git

    clone = @commands.index { |command| command[1] == "clone" }
    assert_equal({ "GIT_ALLOW_PROTOCOL" => "http:https" }, @options[clone][:env])
    assert_equal Capturers.max_bytes, @options[clone][:max_dir_bytes]
  end

  test "the repository's own attributes cannot drop or change files in the zip" do
    run_git

    assert_equal Capturers::Git::NEUTRAL_ATTRIBUTES, @attributes["repo.git"]
    assert_includes @attributes["repo.git"], "-filter"
  end

  test "an empty repository keeps the refs only, because git refuses an empty bundle" do
    outputs = run_git(head: nil)

    assert_equal %w[refs.txt], outputs.map { |o| File.basename(o.path) }
    assert_includes @capture.log, "no commits"
    assert_not @commands.any? { |command| command.include?("bundle") || command.include?("archive") }
  end

  test "the refs come from packed-refs, without the header and the peeled lines" do
    run_git

    assert_equal "HEAD -> refs/heads/main\n#{COMMIT} refs/heads/main\n", File.read(File.join(@workdir, "refs.txt"))
  end

  test "every git step gets the time left in the capture" do
    stub_method(Capturers, :timeout, 120) { run_git }

    assert @options.all? { |options| options[:timeout].between?(1, 120) }
  end

  test "git archive runs with a size watch" do
    run_git

    archive = @commands.index { |command| command.include?("archive") }
    assert @options[archive][:max_dir_bytes].positive?
  end

  test "a zip with too many entries is left out" do
    outputs = stub_const_entries(2) { run_git }

    assert_equal %w[repo.bundle refs.txt], outputs.map { |o| File.basename(o.path) }
    assert_includes @capture.log, "entries, past the limit of 2"
  end

  test "a zip with exactly 65,535 entries has no zip64 record, and its count is known" do
    file = File.join(@workdir, "full.zip")
    File.binwrite(file, [ "PK\x05\x06", 0, 0, 0xFFFF, 0xFFFF, 0, 0, 0 ].pack("a4vvvvVVv"))

    assert_equal 65_535, Capturers::Git.new(@capture, @workdir).send(:zip_entry_count, file)
  end

  test "a file name with a newline cannot add a line to files.txt" do
    run_git(files: { "evil\ncommit forged" => "x" })

    assert_not file_list.lines.any? { |line| line.start_with?("commit forged") }
    assert_includes file_list, %("#{ROOT}/evil\\ncommit forged")
  end

  test "files.txt takes a file name that is not ASCII" do
    outputs = run_git(files: { "docs/caf\u00e9.md" => "x" })

    assert_equal 4, outputs.size
    assert_includes file_list, "#{ROOT}/docs/caf\u00e9.md\n"
  end

  test "a zip past the size limit is left out, and the capture still succeeds" do
    outputs = stub_method(Capturers, :max_bytes, 100) { run_git }

    assert_equal %w[repo.bundle refs.txt], outputs.map { |o| File.basename(o.path) }
    assert_includes @capture.log, "past the limit of 100"
  end

  # --- Git LFS ---

  test "an LFS pointer file is replaced by its object" do
    run_git(files: { "model.bin" => LFS_POINTER, "README.md" => "# Project\n" })

    assert_equal LFS_CONTENT, zip_files["#{ROOT}/model.bin"]
    assert_includes file_list, "lfs 1 of 1 files fetched\n"
  end

  test "an LFS fetch that fails keeps the pointer files, and the capture still succeeds" do
    outputs = run_git(files: { "model.bin" => LFS_POINTER }, lfs: false)

    assert_equal LFS_POINTER, zip_files["#{ROOT}/model.bin"]
    assert_includes file_list, "lfs 0 of 1 files fetched, the others are pointer files"
    assert_includes @capture.log, "the LFS download failed"
    assert outputs.any? { |o| o.role == "rendition" }
  end

  test "an LFS file keeps the file mode of its pointer" do
    run_git(files: { "tool.bin" => LFS_POINTER }, modes: { "tool.bin" => 0o755 })

    Zip::File.open(File.join(@workdir, "source.zip")) do |zip|
      assert_equal 0o755, zip.find_entry("#{ROOT}/tool.bin").unix_perms
    end
  end

  test "an old hawser pointer with an ext line is found too" do
    pointer = "version https://hawser.github.com/spec/v1\next-0-foo sha256:#{"a" * 64}\noid sha256:#{LFS_OID}\nsize 23\n"
    run_git(files: { "old.bin" => pointer })

    assert_equal LFS_CONTENT, zip_files["#{ROOT}/old.bin"]
  end

  test "a repository without LFS files does not ask for LFS objects" do
    run_git

    assert_not_includes file_list, "lfs "
  end

  # --- Submodules ---

  test "a submodule is fetched at its commit and put in the zip at its path" do
    run_git(files: { ".gitmodules" => "[submodule]\n", "README.md" => "x" }, gitmodules: GITMODULES)

    assert_equal "int x;\n", zip_files["#{ROOT}/vendor/lib/lib.c"]
    assert_includes @commands, [ "git", "-C", "submodule-0.git", "fetch", "--quiet", "--depth=1",
                                 "https://github.com/someone/lib.git", SUB_COMMIT ]
    assert_includes file_list, "submodule vendor/lib #{SUB_COMMIT} ../lib.git: included"
    assert_equal Capturers::Git::NEUTRAL_ATTRIBUTES, @attributes["submodule-0.git"]
    assert_not File.exist?(File.join(@workdir, "submodule-0.git")), "the submodule clone is removed"
  end

  test "a submodule file with a name longer than the file system takes is in the zip in full" do
    long = "l" * 300
    outputs = run_git(files: { ".gitmodules" => "[submodule]\n" }, gitmodules: GITMODULES,
                      sub_files: { "lib.c" => "int x;\n", long => "long\n" }, sub_modes: { long => 0o644 })

    assert_equal "long\n", zip_files["#{ROOT}/vendor/lib/#{long}"], "the zip holds the file under its full name"
    assert_equal "int x;\n", zip_files["#{ROOT}/vendor/lib/lib.c"], "the other files of the submodule are still there"
    assert_includes file_list, "submodule vendor/lib #{SUB_COMMIT} ../lib.git: included"
    assert_not_includes zip_files.keys, Capturers::Git::MERGE_PLACEHOLDER, "no placeholder is left in the zip"
    assert_equal %w[original metadata rendition metadata], outputs.map(&:role), "the capture keeps the zip"
  end

  # rubyzip turns a "\\" in an entry name into "/" when it reads the entry, so a submodule file
  # named "x\\" comes back as "x/". Every reader of a zip takes a name that ends in "/" for a
  # directory, so such an entry must not go in as a file: it would promise bytes that an extractor
  # drops. Before #100 it raised ArgumentError and failed the whole capture.
  test "a submodule file whose name reads back as a directory stays out, and the capture succeeds" do
    outputs = run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES,
                      sub_files: { "lib.c" => "int x;\n", "trap\\" => "dropped\n" })

    assert_equal "int x;\n", zip_files["#{ROOT}/vendor/lib/lib.c"]
    assert_not_includes zip_files.keys, "#{ROOT}/vendor/lib/trap/"
    assert_not_includes zip_files.keys, "#{ROOT}/vendor/lib/trap"
    assert_not_includes file_list, "trap", "a name a reader cannot deliver is in no file list"
    assert_includes file_list, "submodule vendor/lib #{SUB_COMMIT} ../lib.git: included"
    assert_equal %w[original metadata rendition metadata], outputs.map(&:role)
  end

  # merge_zip may use a placeholder name with no slash in it only because every entry of the zip is
  # under the zip's root. Lose the prefix in archive_tree and the placeholder could be a file of
  # the repository, so this holds the invariant that the placeholder rests on.
  test "every entry of the zip is under the zip's root, in the repository and in a submodule" do
    placeholder = Capturers::Git::MERGE_PLACEHOLDER
    run_git(files: { ".gitmodules" => "x", placeholder => "mine\n" }, gitmodules: GITMODULES,
            sub_files: { placeholder => "theirs\n", "lib.c" => "int x;\n" })

    assert_operator zip_files.size, :>=, 4
    zip_files.each_key { |name| assert name.start_with?("#{ROOT}/"), "#{name} is not under #{ROOT}/" }
    # So a file named like the placeholder, on either side, keeps its own bytes.
    assert_equal "mine\n", zip_files["#{ROOT}/#{placeholder}"], "the repository's own file"
    assert_equal "theirs\n", zip_files["#{ROOT}/vendor/lib/#{placeholder}"], "the submodule's file"
    assert_includes file_list, "submodule vendor/lib #{SUB_COMMIT} ../lib.git: included"
  end

  test "two submodule sections on one path merge, and the last write wins" do
    modules = "submodule.a.path vendor/lib\nsubmodule.a.url ../lib.git\n" \
              "submodule.b.path vendor/lib\nsubmodule.b.url ../lib.git\n"
    # Each clone writes its own bytes, so the assert below says which write the zip kept.
    trees = ->(gitdir) { { "lib.c" => "from #{gitdir}\n" } }
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules, sub_files: trees)

    assert_equal "from submodule-1.git\n", zip_files["#{ROOT}/vendor/lib/lib.c"], "the second section wins"
    assert_equal 2, file_list.lines.count { |line| line.include?("../lib.git: included") }
  end

  test "a host that does not serve a commit by its id gets a fetch of its branches" do
    run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES, submodule: :branches)

    assert_includes zip_files.keys, "#{ROOT}/vendor/lib/lib.c"
    assert @commands.any? { |command| command.include?("+refs/heads/*:refs/heads/*") }
  end

  test "a submodule that cannot be fetched is noted, and the capture still succeeds" do
    outputs = run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES, submodule: :none)

    assert_not zip_files.keys.any? { |name| name.include?("vendor/lib") }
    assert_match %r{submodule vendor/lib #{SUB_COMMIT} \.\./lib\.git: skipped, }, file_list
    assert outputs.any? { |o| o.role == "rendition" }
  end

  test "a submodule whose path is not valid UTF-8 is noted, not dropped" do
    run_git(files: { ".gitmodules" => "x" }, gitmodules: "submodule.a.path caf\xE9\nsubmodule.a.url ../a.git\n")

    assert_includes file_list, "submodule caf\uFFFD ../a.git: skipped, its path is not valid UTF-8"
  end

  test "submodules whose names are not valid UTF-8 are read, and names that look the same stay apart" do
    modules = "submodule.caf\xE9.path caf\xE9\nsubmodule.caf\xE9.url ../e.git\nsubmodule.caf\xE9.update none\n" \
              "submodule.caf\xE8.path lib/good\nsubmodule.caf\xE8.url ../good.git\n"
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules)

    # With more than the prefix in the pattern, the real git leaves such a name out.
    assert_equal "^submodule\\.", @commands.find { |command| command.include?("--get-regexp") }.last
    assert_includes file_list, "submodule caf\uFFFD ../e.git: skipped, its path is not valid UTF-8"
    assert_includes file_list, "submodule lib/good #{SUB_COMMIT} ../good.git: included"
  end

  test "a submodule URL that is not http or https is not fetched" do
    modules = "submodule.a.path a\nsubmodule.a.url file:///etc\nsubmodule.b.path b\nsubmodule.b.url ext::sh -c id\n"
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules)

    assert_includes file_list, "submodule a #{SUB_COMMIT} file:///etc: skipped, not an http or https URL"
    assert_includes file_list, "submodule b #{SUB_COMMIT} ext::sh -c id: skipped, not an http or https URL"
    assert_not @commands.any? { |command| command.include?("fetch") }
  end

  test "an ssh submodule URL is fetched over https" do
    modules = "submodule.a.path a\nsubmodule.a.url git@github.com:other/a.git\n"
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules)

    assert @commands.any? { |command| command.include?("https://github.com/other/a.git") }
  end

  test "a submodule path that leaves the zip's root is ignored" do
    modules = "submodule.a.path ../../etc\nsubmodule.a.url https://example.org/a.git\n" \
              "submodule.b.path /abs\nsubmodule.b.url https://example.org/b.git\n"
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules)

    assert_not_includes file_list, "submodule "
    assert_not @commands.any? { |command| command.include?("ls-tree") }
  end

  test "a repository without .gitmodules does not read the submodule config" do
    run_git

    assert_not @commands.any? { |command| command.include?("--blob") }
  end

  test "the LFS files of a Hugging Face repository stay pointers, and files.txt says where they are" do
    run_git(capture_for("https://huggingface.co/someone/project"), files: { "model.bin" => LFS_POINTER })

    assert_equal LFS_POINTER, zip_files["#{ROOT}/model.bin"]
    assert_includes file_list, "see the huggingface capture for the files"
  end

  # --- The clone URL ---

  {
    "https://github.com/someone/project/tree/main/lib" => "https://github.com/someone/project.git",
    "https://codeberg.org/someone/project/src/branch/main" => "https://codeberg.org/someone/project",
    "https://gitlab.com/group/sub/project/-/tree/main" => "https://gitlab.com/group/sub/project",
    "https://gitlab.com/group/project/tree/main" => "https://gitlab.com/group/project",
    "https://hf.co/datasets/someone/project/tree/main" => "https://huggingface.co/datasets/someone/project",
    "https://huggingface.co/someone/project/blob/main/a.bin" => "https://huggingface.co/someone/project",
    "https://example.org/scm/team/project.git" => "https://example.org/scm/team/project.git",
    "https://example.org/project.git?ref=main" => "https://example.org/project.git",
    "https://gitlab.com/g/p/-/blob/main/vendor/x.git" => "https://gitlab.com/g/p"
  }.each do |url, clone_url|
    test "#{url} clones #{clone_url}" do
      run_git(capture_for(url))

      assert_equal clone_url, @commands.find { |command| command[1] == "clone" }[-2]
      assert_not @commands.any? { |command| command[1] == "ls-remote" }, "no probe is needed"
    end
  end

  test "a gitlab.com path in a subgroup is found by asking the host" do
    run_git(capture_for("https://gitlab.com/group/sub/project"), repos: [ "https://gitlab.com/group/sub/project" ])

    assert_equal "https://gitlab.com/group/sub/project", @commands.find { |command| command[1] == "clone" }[-2]
  end

  test "a gitlab.com path that no probe finds clones its first two segments" do
    run_git(capture_for("https://gitlab.com/group/sub/project"))

    probes = @commands.select { |command| command[1] == "ls-remote" }.map { |command| command[-2] }
    assert_equal [ "https://gitlab.com/group/sub/project" ], probes
    assert_equal "https://gitlab.com/group/sub", @commands.find { |command| command[1] == "clone" }[-2]
  end

  test "a gitlab.com probe that gets no answer fails, and never clones a shorter path" do
    error = assert_raises(Capturers::ToolFailed) do
      run_git(capture_for("https://gitlab.com/group/sub/project"), probe_error: "fatal: unable to access: The requested URL returned error: 502")
    end

    assert_includes error.message, "could not tell if https://gitlab.com/group/sub/project is a repository"
    assert_not @commands.any? { |command| command[1] == "clone" }
  end

  test "an ssh:// submodule URL with a port is fetched over https without the port" do
    modules = "submodule.a.path a\nsubmodule.a.url ssh://git@example.org:2222/team/a.git\n"
    run_git(files: { ".gitmodules" => "x" }, gitmodules: modules)

    assert @commands.any? { |command| command.include?("https://example.org/team/a.git") }
  end

  test "submodule files keep their file mode" do
    run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES, sub_modes: { "lib.c" => 0o755 })

    Zip::File.open(File.join(@workdir, "source.zip")) do |zip|
      assert_equal 0o755, zip.find_entry("#{ROOT}/vendor/lib/lib.c").unix_perms
    end
  end

  test "a submodule that would pass the entry limit is skipped" do
    stub_const_entries(3) { run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES) }

    assert_includes file_list, "skipped, it would pass the limit of 3 entries"
  end

  test "the read of an LFS pointer stops at the limit when the zip header gives a small size" do
    pointer = LFS_POINTER.sub("oid", "ext-0-x #{"a" * 100_000}\noid")
    without_rubyzip_size_check do
      run_git(files: { "model.bin" => pointer }, claimed_sizes: { "model.bin" => 100 })
    end

    assert_not_includes file_list, "lfs "
  end

  test "a zip that rubyzip refuses is left out, and the bundle is kept" do
    outputs = run_git(files: { "model.bin" => "a" * 100_000 }, claimed_sizes: { "model.bin" => 100 })

    assert_equal %w[original metadata], outputs.map(&:role)
    assert_includes @capture.log, "the zip of the files was left out"
  end

  test "a submodule that inflates past the disk limit is skipped, whatever size its header gives" do
    sub_files = { "a.c" => "int a;\n", "zeros.bin" => "\0" * 1_000_000 }
    [ {}, { "zeros.bin" => 10 } ].each do |claimed_sizes|
      FileUtils.rm_rf(Dir.glob(File.join(@workdir, "*")))
      with_env("CAPTURE_MAX_BYTES" => "20000") do
        without_rubyzip_size_check do
          run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES, sub_files: sub_files, claimed_sizes: claimed_sizes)
        end
      end

      assert_match(/skipped, its files inflate past the \d+ bytes left/, file_list)
      assert_equal [ "#{ROOT}/.gitmodules" ], zip_files.keys, "nothing of the submodule is in the zip"
    end
  end

  test "a submodule whose zip rubyzip refuses is skipped whole" do
    run_git(files: { ".gitmodules" => "x" }, gitmodules: GITMODULES,
            sub_files: { "a.c" => "int a;\n", "zeros\n.bin" => "\0" * 100_000 }, claimed_sizes: { "zeros\n.bin" => 10 })

    assert_match(/skipped, "Entry .*zeros\\n\.bin/, file_list, "the name in the message cannot add a line")
    assert_equal [ "#{ROOT}/.gitmodules" ], zip_files.keys
  end

  test "with a token, git gets it as config for https://github.com/ only, never on the command line" do
    with_env("GITHUB_TOKEN" => "ghp_test") { run_git }

    clone = @commands.index { |command| command[1] == "clone" }
    env = @options[clone][:env]
    assert_equal "http:https", env["GIT_ALLOW_PROTOCOL"]
    assert_equal "http.https://github.com/.extraHeader", env["GIT_CONFIG_KEY_0"]
    assert_equal "Authorization: Basic #{Base64.strict_encode64("x-access-token:ghp_test")}", env["GIT_CONFIG_VALUE_0"]
    assert @commands.flatten.none? { |part| part.to_s.include?("ghp_test") }
    assert @capture.log.present?
    assert_not_includes @capture.log, "ghp_test"
  end

  test "with a token, a submodule fetch never gets it" do
    with_env("GITHUB_TOKEN" => "ghp_test") { run_git(files: { ".gitmodules" => "[submodule]\n", "README.md" => "x" }, gitmodules: GITMODULES) }

    fetches = @commands.each_index.select { |i| @commands[i][3] == "fetch" }
    assert fetches.any?
    fetches.each { |i| assert_equal({ "GIT_ALLOW_PROTOCOL" => "http:https" }, @options[i][:env]) }
  end

  # --- The history check ---

  EARLIER = "fedcba9876543210fedcba9876543210fedcba98".freeze

  def earlier_archive(revision: EARLIER, at: 1.day.ago, git: "done", url: "https://github.com/someone/project", finished_at: at)
    archive = create_archive(url: url, revision: revision, created_at: at)
    archive.captures.create!(method_name: "git", status: git, position: 0, finished_at: finished_at)
    archive
  end

  def history
    @capture.archive.reload.then { |archive| [ archive.previous_revision, archive.history ] }
  end

  test "an earlier commit that is an ancestor means the history continues" do
    earlier_archive(revision: "a" * 40, at: 2.days.ago)
    earlier_archive
    run_git

    assert_equal [ EARLIER, "continues" ], history, "the newest earlier archive counts"
    assert_includes @commands, [ "git", "--no-replace-objects", "-C", "repo.git", "merge-base", "--is-ancestor", EARLIER, COMMIT ]
  end

  test "an earlier commit that is not an ancestor means the history was rewritten" do
    earlier_archive
    run_git(ancestor: 1)

    assert_equal [ EARLIER, "rewritten" ], history
    assert_includes @capture.log, "the earlier commit #{EARLIER} is not in this history"
  end

  test "an earlier commit that the clone does not have means the history was rewritten" do
    earlier_archive
    run_git(ancestor: 128, ancestor_output: "fatal: Not a valid commit name #{EARLIER}\n")

    assert_equal [ EARLIER, "rewritten" ], history
  end

  test "a repository with no commit any more was rewritten" do
    earlier_archive
    run_git(head: nil)

    assert_equal [ EARLIER, "rewritten" ], history
  end

  test "a HEAD that names a missing branch is no answer, because the other branches can hold the commit" do
    earlier_archive
    run_git(head: nil, refs: true)

    assert_equal [ EARLIER, nil ], history
    assert_includes @capture.log, "the history check gave no answer (HEAD names no commit)"
  end

  test "a shallow repository is no answer, unless the commit is an ancestor" do
    earlier_archive
    run_git(shallow: true, ancestor: 128, ancestor_output: "fatal: Not a valid commit name #{EARLIER}\n")

    assert_equal [ EARLIER, nil ], history
  end

  test "an earlier archive that finished while this capture ran does not count" do
    earlier_archive(finished_at: 1.minute.ago)
    @capture.update!(started_at: 5.minutes.ago)
    run_git(ancestor: 1)

    assert_equal [ nil, nil ], history
  end

  test "no earlier archive means nothing to compare" do
    earlier_archive(url: "https://github.com/someone/other")
    earlier_archive(git: "failed")
    earlier_archive(revision: nil)
    earlier_archive(at: 1.day.from_now)
    run_git

    assert_equal [ nil, nil ], history
    assert_not @commands.any? { |command| command.include?("merge-base") }
  end

  test "a history check with no answer is not a rewrite, and the capture still succeeds" do
    earlier_archive
    [ { ancestor: 128, ancestor_output: "fatal: unable to read tree\n" }, { ancestor: Capturers::Timeout.new("too slow") } ].each do |answer|
      outputs = run_git(**answer)

      assert_equal [ EARLIER, nil ], history
      assert_includes @capture.log, "the history check gave no answer"
      assert outputs.any? { |o| o.role == "rendition" }
      FileUtils.rm_rf(Dir.children(@workdir).map { |name| File.join(@workdir, name) })
    end
  end

  test "the archive keeps the name of the default branch" do
    run_git(branch: "refs/heads/feature/x")

    assert_equal "feature/x", @capture.archive.reload.default_branch
  end

  test "a default branch whose name is not valid UTF-8 is kept with a replacement character" do
    run_git(branch: "refs/heads/caf\xE9")

    assert_equal "caf\uFFFD", @capture.archive.reload.default_branch
  end
end
