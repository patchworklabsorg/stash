require "test_helper"

class StuckArchivesJobTest < ActiveJob::TestCase
  test "a lost capture job: the unfinished captures fail and the archive finishes with what it has" do
    archive = make_stuck(create_archive_with_captures({ "git" => "done", "page" => "running", "github" => "queued" }))

    StuckArchivesJob.perform_now

    assert_equal "partial", archive.reload.status
    assert_not_nil archive.completed_at
    assert_equal %w[done failed failed], archive.captures.map(&:status)
    lost = archive.captures.second
    assert_equal [ "the job was lost", "unexpected" ], [ lost.error, lost.error_code ]
    assert_not_nil lost.finished_at
  end

  test "a lost archive job: the archive with no captures fails, with a reason" do
    archive = make_stuck(create_archive)

    StuckArchivesJob.perform_now

    assert_equal "failed", archive.reload.status
    assert_equal "the job was lost", archive.problem[:message]
  end

  test "an archive that was left with only skipped captures gets its page capture" do
    archive = create_archive_with_captures({ "document" => "skipped" })
    archive.update_columns(status: "queued", completed_at: nil)
    make_stuck(archive)

    assert_enqueued_jobs(1, only: CaptureJob) { StuckArchivesJob.perform_now }

    assert_equal "queued", archive.reload.status
    assert_equal %w[document page], archive.captures.map(&:method_name)
    assert_not archive.stuck?
  end

  test "the patch app is told once when the sweep ends its archive" do
    archive = make_stuck(create_archive(client_id: "krater"))
    told = []

    stub_method(Events, :archive_finished, ->(finished) { told << [ finished.id, finished.status ] }) do
      2.times { StuckArchivesJob.perform_now }
    end

    assert_equal [ [ archive.id, "failed" ] ], told
  end

  test "a lost rerun gives the archive the status of the captures it has" do
    archive = create_archive_with_captures({ "git" => "done", "page" => "failed" })
    archive.start_rerun!
    assert_equal "queued", archive.status
    make_stuck(archive)

    StuckArchivesJob.perform_now

    assert_equal "partial", archive.reload.status
    assert_not_nil archive.completed_at
    assert_equal [ 1, 1 ], archive.captures.map(&:attempt)
  end

  test "a lost capture of a rerun fails, and the earlier attempt stays" do
    archive = create_archive_with_captures({ "page" => "done" })
    run = archive.start_rerun!
    archive.captures.create!(method_name: "page", attempt: run[:attempt], status: "running")
    make_stuck(archive)

    StuckArchivesJob.perform_now

    assert_equal "failed", archive.reload.status
    assert_equal({ 1 => "done", 2 => "failed" }, archive.captures.to_h { |c| [ c.attempt, c.status ] })
  end

  test "an archive whose captures all finished gets its status" do
    archive = create_archive_with_captures({ "page" => "running" })
    archive.captures.update_all(status: "done")
    make_stuck(archive)

    StuckArchivesJob.perform_now

    assert_equal "done", archive.reload.status
  end

  test "an archive that still makes progress is left alone" do
    archive = create_archive_with_captures({ "git" => "done", "page" => "running" })
    archive.update_columns(created_at: 1.day.ago, updated_at: Archive.stuck_after.ago + 1.minute)

    StuckArchivesJob.perform_now

    assert_equal "running", archive.reload.status
    assert_equal "running", archive.captures.last.status
  end

  test "a finished archive is left alone" do
    archive = make_stuck(create_archive_with_captures({ "page" => "done" }))

    assert_no_changes(-> { archive.reload.updated_at }) { StuckArchivesJob.perform_now }
  end

  test "a job that waits in the queue is late, not lost" do
    unplanned = make_stuck(create_archive(url: "https://example.org/a"))
    planned = make_stuck(create_archive_with_captures({ "page" => "queued" }, url: "https://example.org/b"))
    jobs = [ ArchiveJob.new(unplanned), CaptureJob.new(planned.captures.first) ].map { |job| GoodJob::Job.enqueue(job) }

    StuckArchivesJob.perform_now
    assert_equal %w[queued queued], [ unplanned, planned ].map { |archive| archive.reload.status }

    jobs.each { |job| job.update!(performed_at: 2.hours.ago, finished_at: 1.hour.ago, executions_count: 1) }
    StuckArchivesJob.perform_now
    assert_equal %w[failed failed], [ unplanned, planned ].map { |archive| archive.reload.status }
  end

  test "a job whose worker died waits for the next worker, until it has killed too many" do
    archive, job = running_archive_and_job(performed_at: 2.hours.ago, executions_count: StuckArchivesJob::MAX_RUNS)

    StuckArchivesJob.perform_now
    assert_equal "running", archive.reload.status

    job.update!(performed_at: 1.minute.ago, executions_count: StuckArchivesJob::MAX_RUNS + 1)
    StuckArchivesJob.perform_now
    assert_equal "failed", archive.reload.status
  end

  test "a job that a worker holds is alive until it runs past stuck_after" do
    archive, job = running_archive_and_job(performed_at: 1.minute.ago, executions_count: 1)

    job.with_advisory_lock do
      StuckArchivesJob.perform_now
      assert_equal "running", archive.reload.status

      job.update!(performed_at: Archive.stuck_after.ago - 1.minute)
      StuckArchivesJob.perform_now
      assert_equal "failed", archive.reload.status
    end
  end

  test "the sweep runs before the captures that wait" do
    assert_operator StuckArchivesJob.new.priority, :<, CaptureJob.new.priority.to_i
  end

  test "an archive that raises does not stop the others" do
    archives = %w[a b].map { |path| make_stuck(create_archive_with_captures({ "page" => "running" }, url: "https://example.org/#{path}")) }
    # The capture of one archive cannot be saved: its position is not valid.
    archives.min_by(&:id).captures.first.update_columns(position: -1)

    StuckArchivesJob.perform_now

    assert_equal %w[failed running], archives.map { |archive| archive.reload.status }.sort
  end

  private

  def running_archive_and_job(**attributes)
    archive = make_stuck(create_archive_with_captures({ "page" => "running" }))
    [ archive, GoodJob::Job.enqueue(CaptureJob.new(archive.captures.first)).tap { |job| job.update!(attributes) } ]
  end

  def make_stuck(archive)
    archive.update_columns(updated_at: Archive.stuck_after.ago - 1.minute)
    archive
  end
end
