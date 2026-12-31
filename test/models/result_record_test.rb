require "test_helper"

class ResultRecordTest < ActiveSupport::TestCase
  FILE = { "name" => "model.pt", "size_bytes" => 7, "sha256" => "a" * 64 }.freeze

  def build(**attributes)
    ResultRecord.new(client_id: "krater", project: "prj_1", url: "https://krater.example.org/admin/archives/1", files: [ FILE ], **attributes)
  end

  test "a signed storage URL is refused" do
    [ "https://s3.example.org/archive/1/model.pt?X-Amz-Signature=abc", "https://s3.example.org/model.pt%3FX-Amz-Signature=abc", "https://krater.example.org/a?", "https://krater.example.org/a#b",
      "https://user:secret@krater.example.org/a", "javascript:alert(1)", "/admin/archives/1", "https://", "" ].each do |url|
      assert_not build(url: url).valid?, url
    end
    assert_predicate build, :valid?
  end

  test "a file needs a name, a size and a SHA-256, and nothing else is kept" do
    [ FILE.except("sha256"), FILE.merge("sha256" => "a" * 63), FILE.merge("sha256" => "#{"a" * 64}\n"), FILE.merge("size_bytes" => -1),
      FILE.merge("size_bytes" => "7"), FILE.merge("size_bytes" => 2**63), FILE.merge("name" => ""), FILE.merge("name" => "a\0"),
      FILE.merge("name" => "a" * 1025), "model.pt", nil ].each do |file|
      assert_not build(files: [ file ]).valid?, file.inspect
    end
    assert_not build(files: {}).valid?

    record = build(files: [ FILE.merge("download_url" => "https://s3.example.org/x?signature=1") ])
    record.save!
    assert_equal [ FILE ], record.files
  end

  test "a signature is cut from every text, and the record is kept" do
    signed = [ "https://s3.example.org/x.pt?X-Amz-Expires=9&X-Amz-Signature=SECRET", "jobs/1/x.pt?X-Amz-Algorithm=A&X-Amz-Signature=SECRET",
      "x.pt?AWSAccessKeyId=a&Signature=SECRET&Expires=1", "x.pt?X-Goog-Signature=SECRET", "x.pt?sv=1&sig=SECRET", "x.pt?token=1&SIG=SECRET",
      "https%3A%2F%2Fs3.example.org%2Fx.pt%3FX-Amz-Signature%3DSECRET", "x.pt%3Fsv%3D1%26sig%3DSECRET" ]
    plain = [ "what is this? a file & a=b.txt", "design=1&signal=2", "a?b=c", "https://krater.example.org/projects/1", "é ü" ]

    record = build(files: (signed + signed + plain).map { |name| FILE.merge("name" => name) },
      reference: signed.each_with_index.to_h { |text, n| [ "key#{n}", text ] }.merge("https://s3.example.org/x?X-Amz-Signature=SECRET" => "a"))
    record.save!

    assert_not_includes record.reload.attributes.to_json, "SECRET"
    assert_equal "jobs/1/x.pt?", record.files.second["name"]
    assert_equal plain, record.files.last(plain.size).pluck("name")
  end

  test "a cut keeps a text within its limit, and a project id with a signature is refused" do
    record = build(files: [ FILE.merge("name" => "#{"a" * 1019}&sig=") ], reference: { "a" => "#{"a" * 2043}&sig=" })
    assert_predicate record, :valid?

    record.project = "x?sig=SECRET"
    assert_not record.valid?
  end

  test "a reference is at most 30 strings besides the project" do
    assert_predicate build(reference: (1..30).to_h { |n| [ "key#{n}", "value" ] }), :valid?
    assert_predicate build(reference: { "project_url" => "https://krater.example.org/projects/1" }), :valid?

    [ (1..31).to_h { |n| [ "key#{n}", "value" ] }, { "a" => 1 }, { "a" => "x" * 2049 }, { "a" => "\0" }, nil ].each do |reference|
      assert_not build(reference: reference).valid?, reference.inspect
    end
  end

  test "a PUT replaces the values on the locked row" do
    stored = ->(names) { { client_id: "krater", project: "prj_1", url: "https://krater.example.org/a", reference: {}, files: names.map { |name| FILE.merge("name" => name) } } }
    ResultRecord.store!(**stored.call(%w[a]))
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| queries << payload[:sql] }
    ResultRecord.store!(**stored.call(%w[b]))

    assert_equal 1, queries.grep(/FROM "result_records".*FOR UPDATE/).size
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  test "the counts come from the files, and the reference names the project" do
    record = build(files: [ FILE, FILE.merge("name" => "log", "size_bytes" => 3) ], reference: { "project" => "other", "patch" => "ganymede" })
    record.save!

    assert_equal [ 2, 10 ], [ record.files_count, record.total_bytes ]
    assert_equal({ "project" => "prj_1", "patch" => "ganymede" }, record.reference)
    assert_equal Project.new(app: "krater", id: "prj_1"), Project.of(record)
  end
end
