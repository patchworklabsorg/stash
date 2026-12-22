require "test_helper"

class ProjectTest < ActiveSupport::TestCase
  test "an archive whose project id is too long for the index is stored, and has no project" do
    # Random, so that Postgres cannot compress it below the size limit of an index row.
    archive = create_archive(client_id: "krater", reference: { "project" => SecureRandom.hex(8000) })

    assert archive.persisted?
    assert_nil Project.of(archive)
    assert_equal Project.new(app: "krater", id: "p" * 200),
      Project.of(create_archive(client_id: "krater", reference: { "project" => "p" * 200 }))
  end

  test "a numeric project id finds its archives, and other JSON values name no project" do
    archive = create_archive(client_id: "krater", reference: { "project" => 42 })

    assert_equal [ archive ], Project.of(archive).archives.to_a
    [ nil, "", [], { "id" => 1 } ].each do |value|
      assert_nil Project.of(create_archive(reference: { "project" => value }))
    end
  end

  test "the index serves the query for a project" do
    plan = Archive.transaction do
      Archive.connection.execute("SET LOCAL enable_seqscan = off")
      Project.new(app: "krater", id: "prj_1").archives.explain.inspect
    end

    assert_includes plan, "index_archives_on_project"
  end

  test "the constant and the condition of the index agree" do
    assert_includes Archive::PROJECT_INDEXED, "<= #{Project::MAX_ID}"
  end
end
