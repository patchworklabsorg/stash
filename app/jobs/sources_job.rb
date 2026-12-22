# Looks at the source of each distinct normalized URL that is due (Sources::Check), so a reviewer
# sees when the original is gone. GoodJob's cron runs it (config/initializers/good_job.rb).
#
# One run looks at PER_HOST sources of one host at most, so Stash does not send many requests to
# one site, and a host with many archives does not hold back the others. It starts no new look
# after RUN_BUDGET. The sources that are left stay due, and the next run takes the oldest first.
class SourcesJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  queue_as :default
  # One run at a time. Runs that waited behind long captures would break the limit per host.
  good_job_concurrency_rule(label: "sources", apply_label: true, total_limit: 1)

  BATCH = 50
  PER_HOST = 4
  RUN_BUDGET = 2.minutes

  def perform(now: Time.current)
    deadline = RUN_BUDGET.from_now
    Archive.sources_due(now, per_host: PER_HOST, limit: BATCH).each do |normalized_url|
      break if Time.current >= deadline

      # An admin can delete the last archive of the URL while the run goes on.
      archive = Archive.where(normalized_url: normalized_url).recent.first
      Sources::Check.call(archive, now: now) if archive
    rescue StandardError => e
      # One bad source must not stop the others.
      Rails.logger.error("Source of #{archive&.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
      Sources::Check.postpone(normalized_url, now: now)
    end
  end
end
