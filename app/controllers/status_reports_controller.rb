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
    captures = GoodJob::Job.where(queue_name: CaptureJob.queue_name)
    @waiting = captures.queued.count
    @running = captures.running.count
    @oldest = captures.queued.order(:scheduled_at).first
  end
end
