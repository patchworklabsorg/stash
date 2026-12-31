require "test_helper"
require "support/fake_capturer"

# The daily look at a followed page: the same text makes no second archive.
class FollowPageJobTest < ActiveJob::TestCase
  include FakeCapturer

  URL = "https://example.org/story".freeze

  # Active Storage uploads a file after the transaction commits, as in CaptureJobTest.
  self.use_transactional_tests = false

  setup do
    @content_type = "text/html"
    @follow, = Follow.start!(url: URL, owner: "krater", reference: { "project" => "prj_1" })
    @first = Follows::Check.call(@follow)
    capture = @first.captures.create!(method_name: "page")
    says("Hello\nUpdated 3 minutes ago") { CaptureJob.perform_now(capture) }
    @first.reload
    clear_enqueued_jobs
  end

  teardown do
    Archive.destroy_all
    Follow.destroy_all
  end

  def says(text, capturer: FakeCapturer::PageSays, &)
    FakeCapturer::PageSays.text = text
    stub_method(Capturers::Download, :content_type, ->(_url) { @content_type }) { with_capturer(capturer, &) }
  end

  def look(text, **options)
    says(text, **options) { FollowPageJob.perform_now(@follow, @first) }
    @follow.reload
  end

  test "the follow's whole day: a page with the same text makes no second archive" do
    now = 25.hours.from_now
    says("Hello\nUpdated 1 day ago") do
      perform_enqueued_jobs(only: FollowPageJob) { assert_nil Follows::Check.call(@follow, now: now) }
    end

    assert_equal [ @first ], @follow.reload.archives.to_a
    assert_equal 1, @follow.archives_count
    assert_in_delta Time.current, @follow.last_unchanged_at, 5
    assert_equal 1, Capture.count
    assert_no_enqueued_jobs only: [ ArchiveJob, CaptureJob ]
  end

  test "a page with the same text for 8 days has 2 archives, the second one a weekly copy" do
    start = @first.created_at
    says("Hello\nUpdated 1 day ago") do
      (1..8 * 24).each do |hours|
        travel_to(start + hours.hours) do
          perform_enqueued_jobs(only: FollowPageJob) { Follows::Check.call(@follow.reload) }
        end
      end
    end

    copy = @follow.reload.last_archive
    assert_equal [ @first, copy ], @follow.archives.to_a
    assert_equal 2, @follow.archives_count
    assert_equal [ nil, "weekly_copy", "done" ], [ @first.follow_reason, copy.follow_reason, copy.status ]
    assert_in_delta start + 7.days, copy.created_at, 1.hour
    assert_equal %w[page.mhtml page.pdf page.png page.txt], copy.artifacts.map(&:filename).sort
  end

  test "FOLLOW_COPY_DAYS sets the age of the last archive at which a copy is kept" do
    @first.update!(created_at: 49.hours.ago)
    look("Hello\nUpdated 1 day ago")
    assert_equal 1, @follow.archives_count

    with_env("FOLLOW_COPY_DAYS" => "2") { look("Hello\nUpdated 1 day ago") }
    assert_equal 2, @follow.archives_count
  end

  test "a follow near its archive limit keeps the rest for changes: no weekly copy, but a new text" do
    @first.update!(created_at: 8.days.ago)
    @follow.update!(archives_count: 90)
    look("Hello\nUpdated 1 day ago")
    assert_equal 90, @follow.archives_count
    assert_not_nil @follow.last_unchanged_at

    look("Hello again")
    assert_equal [ 91, "text_changed" ], [ @follow.archives_count, @follow.last_archive.follow_reason ]
  end

  test "a follow with the most archives gets no weekly copy" do
    @first.update!(created_at: 8.days.ago)
    with_env("FOLLOW_MAX_ARCHIVES" => "1") { look("Hello\nUpdated 1 day ago") }
    assert_equal [ @first ], @follow.archives.to_a
  end

  test "another text keeps the files that were compared as a new archive" do
    look("Hello again")

    archive = @follow.last_archive
    assert_not_equal @first, archive
    assert_equal 2, @follow.archives_count
    assert_equal "text_changed", archive.follow_reason
    assert_equal [ "done", "page", "krater", { "project" => "prj_1" } ], [ archive.status, archive.kind, archive.client_id, archive.reference ]
    assert_not_nil archive.completed_at
    assert_equal "Hello again", archive.page_text.file.download
    assert_equal %w[page.mhtml page.pdf page.png page.txt], archive.artifacts.map(&:filename).sort
    assert_not_nil archive.captures.sole.started_at
    assert_nil @follow.last_unchanged_at
    assert_no_enqueued_jobs only: [ ArchiveJob, CaptureJob ]
  end

  test "a page with no text any more is a change" do
    look(nil)
    assert_equal 2, @follow.archives_count
    assert_nil @follow.last_archive.page_text
  end

  test "a capture that fails makes a normal archive, which records why" do
    [ FakeCapturer::Fails, FakeCapturer::Explodes, FakeCapturer::ErrorPage ].each do |capturer|
      assert_enqueued_with(job: ArchiveJob) { look("Hello", capturer: capturer) }
      assert_equal "queued", @follow.last_archive.status
      @follow.last_archive.destroy!
      @follow.update!(last_archive: @first)
    end
  end

  test "a page that serves a PDF now makes a normal archive" do
    @content_type = "application/pdf"
    assert_enqueued_with(job: ArchiveJob) { look("Hello\nUpdated 3 minutes ago") }
  end

  test "a look that is too late changes nothing" do
    @follow.stop!("requested")
    look("Hello again")
    assert_equal [ 1, nil ], [ @follow.archives_count, @follow.last_unchanged_at ]
  end

  test "a follow that stops during the capture gets no archive" do
    follow = @follow
    capturer = Class.new(FakeCapturer::PageSays) { define_method(:call) { Follow.find(follow.id).stop!("requested") && super() } }
    capturer.text = "Hello again"
    says(nil, capturer: capturer) { FollowPageJob.perform_now(@follow, @first) }

    assert_equal "requested", @follow.reload.stop_reason
    assert_equal 1, @follow.archives_count
  end

  test "files that cannot be stored fail the new archive" do
    job = FollowPageJob.new(@follow, @first)
    job.define_singleton_method(:store) { |*| raise Errno::ENOSPC }
    assert_raises(Errno::ENOSPC) { says("Hello again") { job.perform(@follow, @first) } }

    assert_equal "failed", @follow.reload.last_archive.status
  end

  # Runs the job as GoodJob does after the worker of its first run died.
  def run_after_a_crash(text = "Hello again")
    GoodJob::CurrentThread.execution_interrupted = Time.current
    says(text) { FollowPageJob.perform_now(@follow, @first) }
  ensure
    GoodJob::CurrentThread.execution_interrupted = nil
  end

  test "a look whose worker died does not start again and makes a normal archive" do
    assert_enqueued_with(job: ArchiveJob) { run_after_a_crash }

    archive = @follow.reload.last_archive
    assert_not_equal @first, archive
    assert_empty archive.captures, "the look did not run again"
    assert_equal 2, @follow.archives_count
  end

  test "a worker that died while it stored a change captures the page again for that archive" do
    archive = Follows::Check.new(@follow, Time.current, nil).start_archive(nil, enqueue: false, reason: "weekly_copy")
    capture = archive.captures.create!(method_name: "page", status: "running")

    capture.artifacts.create!(role: "metadata", filename: "page.txt", content_type: "text/plain", byte_size: 1, sha256: "a" * 64)

    run_after_a_crash
    assert_no_enqueued_jobs only: ArchiveJob
    assert_equal 2, @follow.reload.archives_count
    assert_equal "failed", capture.reload.status
    assert_nil archive.reload.follow_reason, "the new capture was not compared"
    says("Hello again") { perform_enqueued_jobs(only: CaptureJob) }
    assert_equal "done", archive.reload.status
    assert_equal "Hello again", archive.page_text.file.download
  end

  test "a worker that died after it stored the copy keeps the reason" do
    look("Hello again")
    run_after_a_crash
    assert_equal [ 2, "text_changed" ], [ @follow.reload.archives_count, @follow.last_archive.follow_reason ]
  end

  test "a host with a private address now makes no archive and does not fail" do
    stub_method(NetworkGuard, :private_host?, true) { look("Hello again") }
    assert_equal 1, @follow.archives_count
  end

  test "a follow that got another URL during the capture gets no archive of the old one" do
    follow = @follow
    capturer = Class.new(FakeCapturer::PageSays) { define_method(:call) { Follow.where(id: follow.id).update_all(url: "#{URL}#b") && super() } }
    capturer.text = "Hello again"
    says(nil, capturer: capturer) { FollowPageJob.perform_now(@follow, @first) }
    assert_equal 1, @follow.reload.archives_count
  end

  test "a new archive clears the last time without a change" do
    look("Hello\nUpdated 1 day ago")
    assert_not_nil @follow.last_unchanged_at
    look("Hello again")
    assert_nil @follow.last_unchanged_at
  end

  test "a deleted last archive takes its last time without a change with it" do
    look("Hello\nUpdated 1 day ago")
    @first.destroy!
    assert_nil @follow.reload.last_unchanged_at
  end

  test "a storage that does not answer keeps the copy" do
    stub_method(PageText, :fingerprint, ->(_text) { raise Errno::ECONNRESET }) { look("Hello\nUpdated 3 minutes ago") }
    assert_equal 2, @follow.archives_count
    assert_nil @follow.last_archive.follow_reason, "nothing was compared"
  end

  test "a last archive whose text file is gone is a change" do
    @first.page_text.file.blob.then { |blob| blob.service.delete(blob.key) }
    look("Hello\nUpdated 3 minutes ago")
    assert_equal 2, @follow.archives_count
  end
end
