require "test_helper"

# The gallery capturer reads gallery-dl's sidecars. Subprocess.run is stubbed: no tool runs.
class Capturers::GalleryTest < ActiveSupport::TestCase
  setup do
    @workdir = Dir.mktmpdir
    @capture = create_archive(url: "https://www.reddit.com/r/diy/comments/abc/post/")
      .captures.create!(method_name: "gallery", status: "running", position: 0)
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  # Runs the capturer with a gallery-dl that writes one photo and this sidecar. Returns post.json.
  def post_for(sidecar)
    ok = Capturers::Subprocess::Result.new(status: Struct.new(:success?, :exitstatus).new(true, 0), output: "")
    gallery_dl = lambda do |*|
      File.write(File.join(@workdir, "post/1.jpg"), "jpg")
      File.write(File.join(@workdir, "post/1.jpg.json"), JSON.generate(sidecar))
      ok
    end
    with_env("YTDLP_PROXY" => "http://outside.example:8080") do
      stub_method(Capturers::Subprocess, :run, gallery_dl) { Capturers::Gallery.new(@capture, @workdir).call }
    end
    JSON.parse(File.read(File.join(@workdir, "post.json")))
  end

  test "the author can be a name (Reddit) or a record with a name" do
    assert_equal "ada", post_for("author" => "ada")["author"]
    FileUtils.rm_rf(Dir.glob("#{@workdir}/*"))
    assert_equal "ada", post_for("author" => { "name" => "ada" })["author"]
  end
end
