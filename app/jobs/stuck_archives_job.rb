# Ends the archives that nothing will finish: no change for Archive.stuck_after, and no job that
# will still do the work. GoodJob's cron runs it every ten minutes (config/initializers/good_job.rb).
#
# The captures that have not finished fail, and the archive finishes with what it has. A capture
# whose job is alive after all still stores its files, and the archive then gets its real status.
class StuckArchivesJob < ApplicationJob
  queue_as :default
  # Before the captures, which would otherwise hold every thread (GoodJob runs the lowest first).
  queue_with_priority(-10)
  LOST = "the job was lost".freeze
  # GoodJob runs a job again when its worker died, without a limit. A job that ran this often and
  # still has not finished kills its worker. ArchiveJob's own retries stay within it.
  MAX_RUNS = 5

  def perform(now: Time.current)
    Archive.stuck(now).find_each do |archive|
      archive.with_lock do
        next if !archive.stuck?(now) || live_job?(archive, now)

        archive.capture_page_instead! ? archive.refresh_status! : archive.fail_unfinished!(LOST)
      end
    rescue StandardError => e
      # One bad archive must not stop the others. The next run tries it again.
      Rails.logger.error("Stuck archive #{archive.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
    end
  end

  private

  # A job is late, not lost, while it waits for a worker (a long queue, a worker that was down, also
  # after its first worker died) or runs for less than stuck_after.
  def live_job?(archive, now)
    ids = [ archive, *archive.captures ].map { |record| record.to_global_id.to_s }
    jobs = GoodJob::Job.where(finished_at: nil)
      .where("serialized_params -> 'arguments' -> 0 ->> '_aj_globalid' IN (?)", ids)
    jobs.any? do |job|
      # performed_at stays set when the worker dies. The advisory lock goes away with it.
      job.performed_at.nil? || (job.executions_count.to_i <= MAX_RUNS &&
        (job.performed_at > now - Archive.stuck_after || !job.advisory_locked?))
    end
  end
end
