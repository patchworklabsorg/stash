require "test_helper"

class ResultRecordTest < ActiveSupport::TestCase
  FILE = { "name" => "model.pt", "size_bytes" => 7, "sha256" => "a" * 64 }.freeze

  def build(**attributes)
    ResultRecord.new(client_id: "krater", project: "prj_1", url: "https://krater.example.org/admin/archives/1", files: [ FILE ], **attributes)
  end

  test "a signed storage URL is refused" do
    [ "https://s3.example.org/archive/1/model.pt?X-Amz-Signature=abc", "https://krater.example.org/a?", "https://krater.example.org/a#b",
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
    assert_not build(files: [ FILE, FILE ]).valid?
    assert_not build(files: {}).valid?

    record = build(files: [ FILE.merge("download_url" => "https://s3.example.org/x?signature=1") ])
    record.save!
    assert_equal [ FILE ], record.files
  end

  test "the counts come from the files, and the reference names the project" do
    record = build(files: [ FILE, FILE.merge("name" => "log", "size_bytes" => 3) ], reference: { "project" => "other", "patch" => "ganymede" })
    record.save!

    assert_equal [ 2, 10 ], [ record.files_count, record.total_bytes ]
    assert_equal({ "project" => "prj_1", "patch" => "ganymede" }, record.reference)
    assert_equal Project.new(app: "krater", id: "prj_1"), Project.of(record)
  end
end
