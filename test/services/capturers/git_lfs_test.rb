require "test_helper"

# The LFS client talks to the batch API in Ruby. WebMock answers; FakeDns resolves.
class Capturers::GitLfsTest < ActiveSupport::TestCase
  CONTENT = "the real model weights\n".freeze
  OID = Digest::SHA256.hexdigest(CONTENT)
  BATCH = "https://github.com/someone/project.git/info/lfs/objects/batch".freeze

  setup do
    @dir = Dir.mktmpdir
    @lines = []
    @client = Capturers::GitLfs.new("https://github.com/someone/project.git", @dir, log: ->(line) { @lines << line })
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  def answer_batch(href, header: {})
    body = { objects: [ { oid: OID, size: CONTENT.bytesize, actions: { download: { href: href, header: header } } } ] }
    stub_request(:post, BATCH).to_return(status: 200, body: JSON.generate(body), headers: { "Content-Type" => "application/vnd.git-lfs+json" })
  end

  test "downloads an object from the href the batch API names, with its header" do
    answer_batch("https://media.example/obj", header: { "Authorization" => "RemoteAuth x" })
    stub_request(:get, "https://media.example/obj").with(headers: { "Authorization" => "RemoteAuth x" }).to_return(body: CONTENT)

    found = @client.fetch({ OID => CONTENT.bytesize }, max_bytes: 1000)

    assert_equal CONTENT, File.read(found[OID])
    assert_requested :post, BATCH, body: hash_including("operation" => "download", "objects" => [ { "oid" => OID, "size" => 23 } ])
  end

  test "the endpoint comes from the clone URL, with .git added when it is missing" do
    stub_request(:post, "https://gitlab.com/g/p.git/info/lfs/objects/batch").to_return(status: 200, body: '{"objects":[]}')

    Capturers::GitLfs.new("https://gitlab.com/g/p", @dir, log: ->(_) { }).fetch({ OID => 1 }, max_bytes: 10)

    assert_requested :post, "https://gitlab.com/g/p.git/info/lfs/objects/batch"
  end

  test "an object that does not match its hash is dropped" do
    answer_batch("https://media.example/obj")
    stub_request(:get, "https://media.example/obj").to_return(body: "something else")

    assert_empty @client.fetch({ OID => CONTENT.bytesize }, max_bytes: 1000)
    assert_not File.exist?(File.join(@dir, OID))
    assert @lines.any? { |line| line.include?("did not match its hash") }
  end

  test "an href on a private address is refused" do
    answer_batch("http://metadata.example/latest/")

    assert_empty @client.fetch({ OID => CONTENT.bytesize }, max_bytes: 1000)
    assert @lines.any? { |line| line.include?("169.254.169.254") }
  end

  test "an object past the budget stays a pointer" do
    answer_batch("https://media.example/obj")

    assert_empty @client.fetch({ OID => CONTENT.bytesize }, max_bytes: 5)
    assert @lines.any? { |line| line.include?("past the size limit") }
  end

  test "a batch API error is a ToolFailed" do
    stub_request(:post, BATCH).to_return(status: 500)

    assert_raises(Capturers::ToolFailed) { @client.fetch({ OID => 1 }, max_bytes: 10) }
  end
end
