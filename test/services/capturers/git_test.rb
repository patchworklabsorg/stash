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

  def run_git(capture = @capture, **options)
    stub_method(Capturers::Subprocess, :run, fake_git(**options)) { Capturers::Git.new(capture, @workdir).call }
  end

  def file_list
    File.read(File.join(@workdir, "files.txt"))
  end

  def zip_files
    Zip::File.open(File.join(@workdir, "source.zip")) do |zip|
      zip.reject(&:directory?).to_h { |entry| [ entry.name, entry.get_input_stream.read ] }
    end
  end

  # A fake git.
  #   head        the commit rev-parse answers, or nil for an empty repository
  #   files       the files at HEAD, by path
  #   gitmodules  what `git config --blob` answers, or nil when it fails
  #   lfs         whether `git lfs fetch` brings the objects
  #   submodule   :by_id (fetch by commit works), :branches (only the second fetch works) or :none
  #   repos       the URLs ls-remote finds
  def fake_git(head: COMMIT, files: { "README.md" => "# Project\n", "lib/main.rb" => "puts 1\n" },
               gitmodules: nil, lfs: true, submodule: :by_id, repos: [])
    ok = Struct.new(:exitstatus) { def success? = exitstatus.zero? }
    lambda do |*args|
      options = args.last.is_a?(Hash) ? args.pop : {}
      @commands << args
      @options << options
      output = ""
      status = 0
      case args
      in [ "git", "clone", *, "repo.git" ] then FileUtils.mkdir_p(File.join(@workdir, "repo.git"))
      in [ "git", "ls-remote", _, url, _ ] then status = repos.include?(url) ? 0 : 128
      in [ "git", "init", "--bare", _, dir ] then FileUtils.mkdir_p(File.join(@workdir, dir))
      in [ "git", "-C", _, "bundle", * ] then File.write(File.join(@workdir, "repo.bundle"), "bundle")
      in [ "git", "-C", _, "for-each-ref", * ] then output = "#{COMMIT} refs/heads/main\n"
      in [ "git", "-C", _, "symbolic-ref", * ] then output = "refs/heads/main\n"
      in [ "git", "-C", _, "rev-parse", * ] then head ? output = "#{head}\n" : status = 1
      in [ "git", "-C", _, "config", "--blob", * ] then gitmodules ? output = gitmodules : status = 1
      in [ "git", "-C", _, "ls-tree", _, "--", path ] then output = "160000 commit #{SUB_COMMIT}\t#{path}\n"
      in [ "git", "-C", _, "lfs", "fetch", * ]
        if lfs
          dir = File.join(@workdir, "repo.git/lfs/objects", LFS_OID[0, 2], LFS_OID[2, 2])
          FileUtils.mkdir_p(dir)
          File.write(File.join(dir, LFS_OID), LFS_CONTENT)
        else
          status = 2
        end
      in [ "git", "-C", _, "fetch", "--quiet", "--depth=1", * ] then status = submodule == :by_id ? 0 : 128
      in [ "git", "-C", _, "fetch", * ] then status = submodule == :none ? 128 : 0
      in [ "git", "-C", gitdir, "archive", _, prefix, output_option, _ ]
        @attributes ||= {}
        @attributes[gitdir] = File.read(File.join(@workdir, gitdir, "info/attributes"))
        root = prefix.delete_prefix("--prefix=")
        tree = gitdir == "repo.git" ? files : { "lib.c" => "int x;\n" }
        target = File.expand_path(output_option.delete_prefix("--output="), File.join(@workdir, gitdir))
        Zip::File.open(target, create: true) do |zip|
          zip.mkdir(root.chomp("/"))
          tree.each { |name, content| zip.get_output_stream("#{root}#{name}") { |file| file.write(content) } }
        end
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
  end

  test "git may use http and https only, and the clone has a size watch" do
    run_git

    clone = @commands.index { |command| command[1] == "clone" }
    assert_equal({ "GIT_ALLOW_PROTOCOL" => "http:https" }, @options[clone][:env])
    assert_equal Capturers.max_bytes, @options[clone][:max_dir_bytes]
  end

  test "the repository's own attributes cannot drop or change files in the zip" do
    run_git

    assert_equal "* -export-ignore -export-subst\n", @attributes["repo.git"]
  end

  test "an empty repository keeps the bundle and the refs only" do
    outputs = run_git(head: nil)

    assert_equal %w[repo.bundle refs.txt], outputs.map { |o| File.basename(o.path) }
    assert_includes @capture.log, "no commits"
    assert_not @commands.any? { |command| command.include?("archive") }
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
    assert_includes @commands, [ "git", "-C", "repo.git", "lfs", "fetch", "origin", COMMIT ]
    assert_includes file_list, "lfs 1 of 1 files fetched\n"
  end

  test "an LFS fetch that fails keeps the pointer files, and the capture still succeeds" do
    outputs = run_git(files: { "model.bin" => LFS_POINTER }, lfs: false)

    assert_equal LFS_POINTER, zip_files["#{ROOT}/model.bin"]
    assert_includes file_list, "lfs 0 of 1 files fetched, the others are pointer files"
    assert_includes @capture.log, "the LFS fetch failed"
    assert outputs.any? { |o| o.role == "rendition" }
  end

  test "a repository without LFS files does not run git lfs" do
    run_git

    assert_not @commands.any? { |command| command.include?("lfs") }
    assert_not_includes file_list, "lfs "
  end

  # --- Submodules ---

  test "a submodule is fetched at its commit and put in the zip at its path" do
    run_git(files: { ".gitmodules" => "[submodule]\n", "README.md" => "x" }, gitmodules: GITMODULES)

    assert_equal "int x;\n", zip_files["#{ROOT}/vendor/lib/lib.c"]
    assert_includes @commands, [ "git", "-C", "submodule-0.git", "fetch", "--quiet", "--depth=1",
                                 "https://github.com/someone/lib.git", SUB_COMMIT ]
    assert_includes file_list, "submodule vendor/lib #{SUB_COMMIT} ../lib.git: included"
    assert_equal "* -export-ignore -export-subst\n", @attributes["submodule-0.git"]
    assert_not File.exist?(File.join(@workdir, "submodule-0.git")), "the submodule clone is removed"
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

  # --- The clone URL ---

  {
    "https://github.com/someone/project/tree/main/lib" => "https://github.com/someone/project.git",
    "https://codeberg.org/someone/project/src/branch/main" => "https://codeberg.org/someone/project",
    "https://gitlab.com/group/sub/project/-/tree/main" => "https://gitlab.com/group/sub/project",
    "https://gitlab.com/group/project" => "https://gitlab.com/group/project",
    "https://gitlab.com/group/project/tree/main" => "https://gitlab.com/group/project",
    "https://example.org/scm/team/project.git" => "https://example.org/scm/team/project.git",
    "https://example.org/project.git?ref=main" => "https://example.org/project.git"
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
end
