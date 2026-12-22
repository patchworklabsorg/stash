require "test_helper"

class ArchiveJobTest < ActiveJob::TestCase
  test "plans the captures from the URL and enqueues one job each" do
    archive = create_archive(url: "https://github.com/patchworklabsorg/stash")

    stub_method(Capturers::Download, :content_type, nil) do
      assert_enqueued_jobs 3, only: CaptureJob do
        ArchiveJob.perform_now(archive)
      end
    end

    assert_equal %w[github git page], archive.captures.map(&:method_name)
    assert_equal [ 0, 1, 2 ], archive.captures.map(&:position)
    assert_equal "repo", archive.reload.kind
  end

  test "uses the server's content type for a plain URL" do
    archive = create_archive(url: "https://example.org/download?id=1")

    stub_method(Capturers::Download, :content_type, "application/pdf") { ArchiveJob.perform_now(archive) }

    assert_equal %w[document], archive.captures.map(&:method_name)
    assert_equal "document", archive.reload.kind
  end

  test "does nothing when the archive already has captures" do
    archive = create_archive_with_captures({ "page" => "done" })

    stub_method(Capturers::Download, :content_type, nil) do
      assert_no_enqueued_jobs { ArchiveJob.perform_now(archive) }
    end
  end

  test "a rerun adds a new attempt of each method and keeps the earlier captures" do
    archive = create_archive_with_captures({ "page" => "done" })
    first = archive.captures.sole

    stub_method(Capturers::Download, :content_type, nil) do
      assert_enqueued_jobs(1, only: CaptureJob) { 2.times { ArchiveJob.perform_now(archive, attempt: 2) } }
    end

    assert_equal [ 1, 2 ], archive.captures.reload.map(&:attempt).sort
    assert_equal "done", first.reload.status
    assert_equal "queued", archive.current_captures.sole.status
  end

  test "a rerun of the failed captures runs those methods only, and does not ask the server" do
    archive = create_archive_with_captures({ "github" => "done", "git" => "failed", "page" => "done" }, url: "https://github.com/someone/project")

    stub_method(Capturers::Download, :content_type, ->(_url) { flunk "asked the server" }) do
      assert_enqueued_jobs(1, only: CaptureJob) { ArchiveJob.perform_now(archive, attempt: 2, methods: %w[git]) }
    end

    assert_equal({ "github" => 1, "git" => 2, "page" => 1 }, archive.current_captures.to_h { |c| [ c.method_name, c.attempt ] })
    assert_equal %w[github git page], archive.current_captures.map(&:method_name), "git keeps its place"
  end

  test "a done method that the URL no longer asks for stays current, with the kind of the archive" do
    [ "text/html", nil ].each do |answer|
      archive = create_archive_with_captures({ "document" => "done" }, url: "https://example.org/download?id=1")
      archive.update!(kind: "document")

      stub_method(Capturers::Download, :content_type, answer) { ArchiveJob.perform_now(archive, attempt: 2) }

      assert_equal({ "document" => "done", "page" => "queued" }, archive.current_captures.to_h { |c| [ c.method_name, c.status ] })
      assert_equal "document", archive.reload.kind
    end
  end

  test "a rerun that finds a document corrects the kind, and the done page stays" do
    archive = create_archive_with_captures({ "page" => "done" }, url: "https://example.org/download?id=1")

    stub_method(Capturers::Download, :content_type, "application/pdf") { ArchiveJob.perform_now(archive, attempt: 2) }

    assert_equal "document", archive.reload.kind
    assert_equal({ "document" => 2, "page" => 1 }, archive.current_captures.to_h { |c| [ c.method_name, c.attempt ] })
  end

  test "an error page from the server does not drop a failed method" do
    archive = create_archive_with_captures({ "document" => "failed" }, url: "https://example.org/download?id=1")
    stub_request(:any, "https://example.org/download?id=1").to_return(status: 503, headers: { "Content-Type" => "text/html" })

    ArchiveJob.perform_now(archive, attempt: 2)

    assert_equal "failed", archive.current_captures.find_by(method_name: "document").status
  end

  test "a server that does not answer does not drop a failed method" do
    archive = create_archive_with_captures({ "document" => "failed" }, url: "https://example.org/download?id=1")

    stub_method(Capturers::Download, :content_type, nil) { ArchiveJob.perform_now(archive, attempt: 2) }

    assert_equal "failed", archive.current_captures.find_by(method_name: "document").status
  end

  test "a failed method that no longer applies in a full rerun is skipped, so its old failure does not count" do
    archive = create_archive_with_captures({ "page" => "failed" }, url: "https://example.org/download?id=1")

    stub_method(Capturers::Download, :content_type, "application/pdf") do
      assert_enqueued_jobs(1, only: CaptureJob) { ArchiveJob.perform_now(archive, attempt: 2) }
    end
    archive.captures.find_by(method_name: "document").update!(status: "done")
    archive.refresh_status!

    assert_equal %w[document page], archive.current_captures.map(&:method_name)
    assert_equal "done", archive.status
    assert_nil archive.problem
    assert_equal 1, archive.captures.where(attempt: 1, status: "failed").count
  end
end
