# The admin status page. The totals come from the last StatusReportsJob. Only the work that has not
# finished is read live, and an index holds that.
class StatusReportsController < ApplicationController
  STUCK_LISTED = 10

  def show
    authorize StatusReport
    @reports = policy_scope(StatusReport).index_by(&:name)
    stuck = policy_scope(Archive).stuck
    @stuck_count = stuck.count
    @stuck = stuck.order(:updated_at).limit(STUCK_LISTED)
    # A job whose worker died waits again: it keeps performed_at, but not its lock.
    due = GoodJob::Job.unfinished.where(scheduled_at: ..Time.current)
    captures = due.where(queue_name: CaptureJob.queue_name)
    @running = captures.running.advisory_locked.count
    @waiting = captures.advisory_unlocked.count
    @oldest = due.advisory_unlocked.order(:scheduled_at).first
  end
end
