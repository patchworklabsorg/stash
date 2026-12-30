require "test_helper"

# The Hugging Face capturer reads the Hub's API and downloads the large files. WebMock answers
# every request: nothing reaches Hugging Face.
class Capturers::HuggingFaceTest < ActiveSupport::TestCase
  HUB = "https://huggingface.co".freeze
  COMMIT = "0123456789abcdef0123456789abcdef01234567".freeze
  WEIGHTS = "the real weights\n".freeze
  FILE = "#{HUB}/datasets/someone/data/resolve/#{COMMIT}/data/a%20b.parquet".freeze

  setup do
    @workdir = Dir.mktmpdir
    @capture = capture_for("#{HUB}/datasets/someone/data")
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  def capture_for(url)
    create_archive(url: url).captures.create!(method_name: "huggingface", status: "running")
  end

  def large(name, content = WEIGHTS, size: content.bytesize)
    { rfilename: name, size: size, lfs: { sha256: Digest::SHA256.hexdigest(content), size: size, pointerSize: 134 } }
  end

  def stub_info(files, path: "datasets/someone/data", **attributes)
    body = { id: "someone/data", sha: COMMIT, gated: false, siblings: [ { rfilename: "README.md", size: 5 }, *files ] }
    stub_request(:get, "#{HUB}/api/#{path}?blobs=true").to_return(body: JSON.generate(body.merge(attributes)))
  end

  def run_capture(capture = @capture)
    stub_method(Capturers::HuggingFace, :pause, nil) { Capturers::HuggingFace.new(capture, @workdir).call }
  end

  test "keeps each large file under its path, and the record of the repository" do
    stub_info([ large("data/a b.parquet") ])
    stub_request(:get, FILE).to_return(status: 302, headers: { "Location" => "https://cdn.example/blob" })
    stub_request(:get, "https://cdn.example/blob").to_return(body: WEIGHTS)

    file, record = run_capture

    assert_equal [ "original", "data/a b.parquet" ], [ file.role, file.filename ]
    assert_equal WEIGHTS, File.read(file.path)
    assert_equal [ "metadata", "huggingface.json" ], [ record.role, record.filename ]
    assert_equal %w[README.md data/a\ b.parquet], JSON.parse(File.read(record.path)).dig("repository", "siblings").pluck("rfilename")
  end

  test "a model has no type in its download URLs" do
    stub_info([ large("model.safetensors") ], path: "models/someone/model")
    stub_request(:get, "#{HUB}/someone/model/resolve/#{COMMIT}/model.safetensors").to_return(body: WEIGHTS)

    assert_equal %w[model.safetensors huggingface.json], run_capture(capture_for("#{HUB}/someone/model")).map(&:filename)
  end

  test "the same content at two paths is downloaded once" do
    stub_info([ large("data/a b.parquet"), large("copy.parquet") ])
    stub_request(:get, FILE).to_return(body: WEIGHTS)

    assert_equal 2, run_capture.size
    assert_requested :get, FILE, times: 1
  end

  test "a repository past the size limit or the file limit fails before any download" do
    stub_info([ large("a.bin", "a"), large("b.bin", "b") ])

    with_env("HUGGINGFACE_MAX_BYTES" => "1") { assert_raises(Capturers::TooLarge) { run_capture } }
    stub_method(Capturers::HuggingFace, :max_files, 1) { assert_raises(Capturers::TooLarge) { run_capture } }
  end

  test "a large file can pass the size limit of the other captures" do
    content = "w" * 5000
    stub_info([ large("data/a b.parquet", content) ])
    stub_request(:get, FILE).to_return(body: content)

    with_env("CAPTURE_MAX_BYTES" => "4000") { assert_equal 2, run_capture.size }
  end

  test "a broken download is tried again, and a file that never matches its hash fails the capture" do
    stub_info([ large("data/a b.parquet") ])
    stub_request(:get, FILE).to_return({ status: 500 }, { body: "x" * WEIGHTS.bytesize }, { body: WEIGHTS })
    assert_equal 2, run_capture.size

    stub_request(:get, FILE).to_return(body: "x" * WEIGHTS.bytesize)
    error = assert_raises(Capturers::ToolFailed) { run_capture }
    assert_includes error.message, "did not match its hash"

    stub_request(:get, FILE).to_return(body: "x" * (WEIGHTS.bytesize + 1))
    error = assert_raises(Capturers::ToolFailed) { run_capture }
    assert_includes error.message, "larger than its record says"
  end

  test "a record that the Hub fails to give is asked for again" do
    record = JSON.generate(sha: COMMIT, siblings: [])
    stub_request(:get, "#{HUB}/api/datasets/someone/data?blobs=true").to_return({ status: 503 }, { body: record })

    assert_equal %w[huggingface.json], run_capture.map(&:filename)
  end

  test "a gated repository and one that the Hub does not show are not public" do
    stub_info([ large("model.bin") ], gated: "manual")
    assert_raises(Capturers::NotPublic) { run_capture }

    stub_request(:get, "#{HUB}/api/datasets/someone/data?blobs=true").to_return(status: 401)
    assert_raises(Capturers::NotPublic) { run_capture }
  end

  test "an answer with the wrong shape fails, and never drops a file in silence" do
    [ [ "x" ], [ { rfilename: "a", lfs: true } ], [ { rfilename: "a", lfs: { sha256: "../../etc", size: 1 } } ],
      [ { rfilename: "a", lfs: { sha256: "a" * 64, size: "1" } } ] ].each do |files|
      stub_info(files)
      assert_raises(Capturers::ToolFailed, files.inspect) { run_capture }
    end
    stub_info([ { rfilename: "model.bin" } ])
    assert_raises(Capturers::ToolFailed, "the Hub left out the sizes") { run_capture }
    stub_info([], sha: "main")
    assert_raises(Capturers::ToolFailed) { run_capture }
    stub_info([], siblings: nil)
    assert_raises(Capturers::ToolFailed) { run_capture }
  end

  test "a long path or one with a control character makes a filename that an artifact can hold" do
    stub_info([ large("#{"d" * 300}/a\nb.bin") ])
    stub_request(:get, %r{\A#{HUB}/datasets/someone/data/resolve/}).to_return(body: WEIGHTS)

    name = run_capture.first.filename
    assert_equal 255, name.length
    assert name.end_with?("d/a_b.bin")
  end
end

# Files that an earlier archive holds. Active Storage uploads after the commit, so these tests run
# without a transaction, as CaptureJobTest does.
class Capturers::HuggingFaceReuseTest < ActiveJob::TestCase
  self.use_transactional_tests = false

  HUB = Capturers::HuggingFaceTest::HUB
  COMMIT = Capturers::HuggingFaceTest::COMMIT
  WEIGHTS = Capturers::HuggingFaceTest::WEIGHTS

  teardown do
    Archive.destroy_all
  end

  def download_url(name) = "#{HUB}/someone/#{name}/resolve/#{COMMIT}/m.bin"

  def archive_model(name, file: "m.bin")
    body = { sha: COMMIT, siblings: [ { rfilename: file, size: WEIGHTS.bytesize, lfs: { sha256: Digest::SHA256.hexdigest(WEIGHTS), size: WEIGHTS.bytesize } } ] }
    stub_request(:get, "#{HUB}/api/models/someone/#{name}?blobs=true").to_return(body: JSON.generate(body))
    stub_request(:get, download_url(name)).to_return(body: WEIGHTS)
    capture = create_archive(url: "#{HUB}/someone/#{name}").captures.create!(method_name: "huggingface")
    CaptureJob.perform_now(capture)
    assert_equal "done", capture.reload.status, capture.error
    capture.artifacts.find_by!(filename: file)
  end

  test "a file of an earlier archive of the URL is shared, and outlives that archive" do
    first = archive_model("model")
    second = archive_model("model")

    assert_requested :get, download_url("model"), times: 1
    assert_equal first.file.blob, second.file.blob
    assert_equal [ first.sha256, first.byte_size ], [ second.sha256, second.byte_size ]

    perform_enqueued_jobs { first.archive.destroy! }
    assert_equal WEIGHTS, second.reload.file.download
  end

  test "a shared file that was renamed has its new name" do
    first = archive_model("model")
    second = archive_model("model", file: "new.bin")

    assert_equal first.file.blob, second.file.blob
    assert_requested :get, download_url("model"), times: 1
  end

  test "it has a queue of its own" do
    captures = %w[huggingface git].map { |method| create_archive.captures.create!(method_name: method) }

    assert_equal %w[huggingface captures], captures.map { |capture| CaptureJob.new(capture).queue_name }
    assert_equal "captures", FollowPageJob.new(Follow.new).queue_name
  end

  test "a file of another repository is not shared" do
    archive_model("model")
    archive_model("other")

    assert_requested :get, download_url("other"), times: 1
  end

  test "a file that is gone from storage is downloaded again" do
    first = archive_model("model")
    first.file.blob.service.delete(first.file.blob.key)

    assert_equal WEIGHTS, archive_model("model").file.download
    assert_requested :get, download_url("model"), times: 2
  end
end
