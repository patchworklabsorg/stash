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

  test "the captures of a pasted list keep its priority, and GoodJob runs them last" do
    list, submission = create_archive, create_archive

    stub_method(Capturers::Download, :content_type, nil) do
      ArchiveJob.set(priority: ArchiveJob::BATCH_PRIORITY).perform_later(list)
      ArchiveJob.perform_later(submission)
      perform_enqueued_jobs(only: ArchiveJob)
    end

    priorities = enqueued_jobs.map { |job| job["priority"] }
    assert_equal [ ArchiveJob::BATCH_PRIORITY, nil ], priorities
    # Rows as GoodJob makes them: no priority becomes its default.
    priorities.each do |priority|
      GoodJob::Job.create!(active_job_id: SecureRandom.uuid, queue_name: "captures", priority: priority || GoodJob::Job::DEFAULT_PRIORITY)
    end
    assert_equal [ GoodJob::Job::DEFAULT_PRIORITY, ArchiveJob::BATCH_PRIORITY ], GoodJob::Job.priority_ordered.pluck(:priority)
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

  test "an error is tried again, and the last attempt fails the archive with the reason" do
    archive = create_archive
    runs = 0

    stub_method(Capturers::Download, :content_type, ->(_url) { runs += 1; raise "the router broke" }) do
      ArchiveJob.perform_later(archive)
      4.times { perform_enqueued_jobs }
      assert_equal "queued", archive.reload.status
      # The last error is raised, so GoodJob records it.
      assert_raises(RuntimeError) { perform_enqueued_jobs }
    end

    assert_equal 5, runs
    assert_no_enqueued_jobs
    assert_equal "failed", archive.reload.status
    assert_not_nil archive.completed_at
    assert_equal "unexpected", archive.problem[:code]
    assert_equal "RuntimeError: the router broke", archive.problem[:message]
  end

  test "an attempt that works after an error plans the captures" do
    archive = create_archive
    runs = 0

    stub_method(Capturers::Download, :content_type, ->(_url) { (runs += 1) == 1 ? raise("once") : nil }) do
      perform_enqueued_jobs(only: ArchiveJob) { ArchiveJob.perform_later(archive) }
    end

    assert_equal %w[page], archive.captures.map(&:method_name)
    assert_equal "queued", archive.reload.status
  end

  test "a capture job that cannot be enqueued leaves no capture row behind" do
    archive = create_archive

    stub_method(Capturers::Download, :content_type, nil) do
      stub_method(CaptureJob, :perform_later, ->(*) { raise "no queue" }) { ArchiveJob.perform_now(archive) }
    end

    assert_empty archive.reload.captures
    assert_enqueued_with(job: ArchiveJob, args: [ archive ])
  end

  test "the last attempt fails the archive also when the plan changed its kind" do
    archive = create_archive(url: "https://example.org/download")

    stub_method(Capturers::Download, :content_type, "application/pdf") do
      stub_method(CaptureJob, :perform_later, ->(*) { raise "no queue" }) do
        ArchiveJob.perform_later(archive)
        4.times { perform_enqueued_jobs }
        assert_raises(RuntimeError) { perform_enqueued_jobs }
      end
    end

    assert_equal "failed", archive.reload.status
    assert_equal "RuntimeError: no queue", archive.problem[:message]
  end

  test "an archive that cannot be loaded is tried again, then the job gives up" do
    archive = create_archive
    ArchiveJob.perform_later(archive)
    archive.destroy!

    4.times { perform_enqueued_jobs }
    assert_enqueued_jobs 1
    assert_raises(ActiveJob::DeserializationError) { perform_enqueued_jobs }
    assert_no_enqueued_jobs
  end

  test "a rerun that never starts leaves the archive with the copy it has" do
    archive = create_archive_with_captures({ "page" => "done" })
    run = archive.start_rerun!

    stub_method(Capturers::Download, :content_type, ->(_url) { raise "the router broke" }) do
      ArchiveJob.perform_later(archive, **run)
      4.times { perform_enqueued_jobs }
      assert_equal "queued", archive.reload.status
      assert_raises(RuntimeError) { perform_enqueued_jobs }
    end

    assert_equal "done", archive.reload.status
    assert_not_nil archive.completed_at
  end
end
