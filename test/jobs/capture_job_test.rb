require "test_helper"
require "support/fake_capturer"

class CaptureJobTest < ActiveJob::TestCase
  include FakeCapturer

  # Active Storage uploads a file after the transaction commits. A transactional test never
  # commits, so these tests run outside one and clean up themselves.
  self.use_transactional_tests = false

  setup do
    @archive = create_archive
    @capture = @archive.captures.create!(method_name: "page")
  end

  teardown do
    Archive.destroy_all
  end

  test "stores the capturer's outputs as artifacts and finishes the capture and the archive" do
    with_capturer(FakeCapturer::Writes) { CaptureJob.perform_now(@capture) }

    @capture.reload
    assert_equal "done", @capture.status
    assert_not_nil @capture.started_at
    assert_not_nil @capture.finished_at
    assert_includes @capture.log, "fake: writing one file"
    assert_includes @capture.log, "stored original hello.txt"

    artifact = @capture.artifacts.sole
    assert_equal "original", artifact.role
    assert_equal "hello.txt", artifact.filename
    assert_equal "text/plain", artifact.content_type
    assert_equal "hello from https://example.org/project\n".bytesize, artifact.byte_size
    assert_equal Digest::SHA256.hexdigest("hello from https://example.org/project\n"), artifact.sha256
    assert artifact.file.attached?
    assert_equal "hello from https://example.org/project\n", artifact.file.download
    assert_match(/\Aart_/, artifact.public_id)

    assert_equal "done", @archive.reload.status
  end

  test "a tool line that Postgres cannot store is kept with a replacement character" do
    with_capturer(FakeCapturer::LogsBadBytes) { CaptureJob.perform_now(@capture) }

    @capture.reload
    assert_equal "done", @capture.status
    assert_includes @capture.log, "* caf\uFFFD\na\uFFFDb\ntext/\u00e9\n"
  end

  test "a done capture of the source itself makes a lost source live; a page capture does not" do
    @archive.update!(source_state: "gone")
    with_capturer(FakeCapturer::Writes) { CaptureJob.perform_now(@capture) }
    assert_equal "gone", @archive.reload.source_state

    file = @archive.captures.create!(method_name: "file", attempt: 2)
    with_capturer(FakeCapturer::Writes) { CaptureJob.perform_now(file) }
    assert_equal "live", @archive.reload.source_state
    assert_not_nil @archive.source_checked_at
  end

  test "a database error while the source is recorded leaves the capture done" do
    file = @archive.captures.create!(method_name: "file")
    with_capturer(FakeCapturer::Writes) do
      stub_method(Archive, :find_by, ->(*) { raise ActiveRecord::Deadlocked, "deadlock" }) { CaptureJob.perform_now(file) }
    end

    assert_equal "done", file.reload.status
  end

  test "stores the visible text of a page as metadata" do
    with_capturer(FakeCapturer::PageWithText) { CaptureJob.perform_now(@capture) }

    artifact = @capture.artifacts.find_by!(filename: "page.txt")
    assert_equal "metadata", artifact.role
    assert_equal "The text of https://example.org/project", artifact.file.download
  end

  test "a Skip makes the capture skipped" do
    with_capturer(FakeCapturer::Skips) { CaptureJob.perform_now(@capture) }

    assert_equal "skipped", @capture.reload.status
    assert_equal "does not apply", @capture.error
    assert_nil @capture.error_code
  end

  test "a capturer error makes the capture failed, with the reason and its code" do
    with_capturer(FakeCapturer::Fails) { CaptureJob.perform_now(@capture) }

    assert_equal "failed", @capture.reload.status
    assert_equal "ToolFailed: the tool said no", @capture.error
    assert_equal "tool_failed", @capture.error_code
    assert_equal "failed", @archive.reload.status
    assert_equal "tool_failed", @archive.problem[:code]
  end

  test "a page that answers 404 fails as not_found, and the error page stays stored" do
    [ FakeCapturer::ErrorPage, FakeCapturer::ErrorPageAfterRefusal ].each.with_index(2) do |capturer, attempt|
      capture = @archive.captures.create!(method_name: "page", attempt: attempt)
      with_capturer(capturer) { CaptureJob.perform_now(capture) }

      assert_equal [ "failed", "not_found" ], [ capture.reload.status, capture.error_code ]
      assert_includes capture.error, "HTTP 404"
      assert_equal %w[page.mhtml page.pdf page.png page.txt], capture.artifacts.map(&:filename).sort
      assert_equal "The text of https://example.org/project", capture.artifacts.find_by!(filename: "page.txt").file.download
      assert_equal [ "failed", "not_found" ], [ @archive.reload.status, @archive.problem[:code] ]
    end
  end

  test "a URL that now resolves to a private address fails with the private_address code, and the capturer never runs" do
    stub_method(NetworkGuard, :private_host?, true) do
      with_capturer(FakeCapturer::Writes) { CaptureJob.perform_now(@capture) }
    end

    assert_equal "failed", @capture.reload.status
    assert_equal "private_address", @capture.error_code
    assert_not_includes @capture.log.to_s, "fake: writing one file"
    assert_includes @archive.reload.problem[:hint], "private or internal network address"
  end

  test "a tool failure after the egress proxy refused a host fails with private_address, and the log names the host" do
    with_capturer(FakeCapturer::RefusedThenFails) { CaptureJob.perform_now(@capture) }

    @capture.reload
    assert_equal "failed", @capture.status
    assert_equal "private_address", @capture.error_code
    assert_includes @capture.error, "intranet.example"
    assert_includes @capture.error, "the tunnel failed"
    assert_includes @capture.log, "egress proxy refused intranet.example"
  end

  test "a private source fails the capture with the not_public code" do
    with_capturer(FakeCapturer::Private) { CaptureJob.perform_now(@capture) }

    assert_equal "failed", @capture.reload.status
    assert_equal "not_public", @capture.error_code
    assert_includes @capture.error, "NotPublic: ask the owner"
    assert_equal "not_public", @archive.reload.problem[:code]
    assert_includes @archive.problem[:hint], "Ask the owner to share it"
  end

  test "an unexpected exception fails the capture and is raised again" do
    assert_raises(ArgumentError) { with_capturer(FakeCapturer::Explodes) { CaptureJob.perform_now(@capture) } }

    assert_equal "failed", @capture.reload.status
    assert_includes @capture.error, "ArgumentError"
    assert_equal "unexpected", @capture.error_code
  end

  # The case that Stash exists for: the source is gone when somebody runs the archive again.
  test "a rerun that fails keeps the files of the first run, and they still download" do
    with_capturer(FakeCapturer::Page) { CaptureJob.perform_now(@capture) }
    @archive.reload.update_column(:revision, "a" * 40)
    files = @capture.reload.artifacts.to_h { |a| [ a.filename, a.file.download ] }
    assert_equal %w[page.mhtml page.pdf page.png], files.keys.sort

    run = @archive.start_rerun!
    assert_equal 3, @archive.artifacts.count
    stub_method(Capturers::Download, :content_type, nil) { ArchiveJob.perform_now(@archive, **run) }
    second = @archive.current_captures.reload.sole
    with_capturer(FakeCapturer::Fails) { CaptureJob.perform_now(second) }

    assert_equal "failed", second.reload.status
    assert_equal "failed", @archive.reload.status
    assert_equal "a" * 40, @archive.revision
    assert_equal files, @capture.reload.artifacts.to_h { |a| [ a.filename, a.file.download ] }
    assert_equal 3, @archive.artifacts.count

    with_capturer(FakeCapturer::Page) do
      run = @archive.start_rerun!
      stub_method(Capturers::Download, :content_type, nil) { ArchiveJob.perform_now(@archive, **run) }
      CaptureJob.perform_now(@archive.current_captures.reload.sole)
    end
    assert_equal "done", @archive.reload.status
    assert_equal 6, @archive.artifacts.count
  end

  test "the archive gets the commit only after the files are stored" do
    @archive.update_column(:revision, "a" * 40)
    second = @archive.captures.create!(method_name: "page", attempt: 2)

    with_capturer(FakeCapturer::Commit) do
      stub_method(Digest::SHA256, :file, ->(*) { raise IOError, "the storage is down" }) do
        assert_raises(IOError) { CaptureJob.perform_now(@capture) }
      end
      assert_equal [ "failed", "a" * 40 ], [ @capture.reload.status, @archive.reload.revision ]

      CaptureJob.perform_now(second.reload)
    end
    assert_equal [ "b" * 40, "continues" ], @archive.reload.values_at(:revision, :history)
  end

  test "a rerun that the method skips fails as not_found when an earlier run is done" do
    @capture.update!(status: "done")
    second = @archive.captures.create!(method_name: "page", attempt: 2)

    with_capturer(FakeCapturer::Skips) { CaptureJob.perform_now(second) }

    assert_equal [ "failed", "not_found" ], [ second.reload.status, second.error_code ]
    assert_equal "failed", @archive.reload.status
    assert @archive.finished?
  end

  test "a finished capture is not run again" do
    @capture.update!(status: "done")

    with_capturer(FakeCapturer::Writes) { CaptureJob.perform_now(@capture) }

    assert_empty @capture.reload.artifacts
  end

  test "when every capture is skipped, a page capture runs in their place" do
    @capture.update!(method_name: "document")

    assert_enqueued_jobs 1, only: CaptureJob do
      with_capturer(FakeCapturer::Skips) { CaptureJob.perform_now(@capture) }
    end
    assert_equal %w[document page], @archive.reload.captures.map(&:method_name)
    assert_not @archive.finished?

    with_capturer(FakeCapturer::Writes) { perform_enqueued_jobs(only: CaptureJob) }
    assert_equal "done", @archive.reload.status
    assert_not_nil @archive.completed_at
  end

  test "the page capture in the place of skipped ones keeps the priority of a pasted list" do
    @capture.update!(method_name: "document")

    with_capturer(FakeCapturer::Skips) do
      CaptureJob.set(priority: ArchiveJob::BATCH_PRIORITY).perform_later(@capture)
      perform_enqueued_jobs(only: CaptureJob)
    end

    assert_equal ArchiveJob::BATCH_PRIORITY, enqueued_jobs.sole["priority"]
  end

  test "a page capture that the rerun dropped runs after all when the other captures are skipped" do
    @capture.update!(status: "failed", started_at: 1.day.ago)
    @archive.captures.create!(method_name: "page", attempt: 2, status: "skipped", position: 1)
    document = @archive.captures.create!(method_name: "document", attempt: 2)

    with_capturer(FakeCapturer::Skips) { CaptureJob.perform_now(document) }

    page = @archive.reload.current_captures.find_by(method_name: "page")
    assert_equal [ 3, "queued" ], [ page.attempt, page.status ]
    assert_not @archive.finished?
  end

  test "a skipped capture next to another one adds no page capture" do
    @capture.update!(method_name: "document")
    @archive.captures.create!(method_name: "git", position: 1)

    assert_no_enqueued_jobs { with_capturer(FakeCapturer::Skips) { CaptureJob.perform_now(@capture) } }
    assert_equal %w[document git], @archive.reload.captures.map(&:method_name)
  end

  test "a capture that finishes after it was declared lost keeps no trace of that" do
    late = Class.new(FakeCapturer::Writes) do
      define_method(:call) do
        Archive.find(capture.archive_id).fail_unfinished!(StuckArchivesJob::LOST)
        super()
      end
    end

    with_capturer(late) { CaptureJob.perform_now(@capture) }

    assert_equal [ "done", nil, nil ], @capture.reload.values_at(:status, :error, :error_code)
    assert_equal "done", @archive.reload.status
  end
end
