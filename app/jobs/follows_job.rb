# Looks at every follow that is due (Follows::Check). GoodJob's cron runs it every few minutes
# (config/initializers/good_job.rb).
#
# The fingerprint (a GitHub API call or `git ls-remote`) is read before the follow is locked,
# so a slow host never holds the row while Krater stops or renews the follow. Then the follow is
# locked and checked again: two runs at the same time never archive one source twice.
#
# A host that does not answer takes up to 30 seconds per follow, so one run starts no new look
# after RUN_BUDGET. The follows that are left stay due, and the next run takes them first.
#
# When few GitHub API requests are left, a look at a GitHub repository waits until the limit
# resets (Github::Budget). Nothing else of the follow changes.
class FollowsJob < ApplicationJob
  queue_as :default
  # RUN_BUDGET ends a run long before this many looks at slow hosts.
  BATCH = 500
  # Under the five minutes between two runs, so slow hosts leave the worker thread free for
  # captures at least half of the time.
  RUN_BUDGET = 2.minutes

  def perform(now: Time.current)
    deadline = RUN_BUDGET.from_now
    Follow.due(now).order(:next_check_at).limit(BATCH).each do |candidate|
      break if Time.current >= deadline

      # A follow past its end time needs no look to stop.
      fingerprint = Follows::Fingerprint.for(candidate) if candidate.ends_at > now
      Follow.transaction do
        # A renewal that changed `watch` since then needs another fingerprint: the next run reads it.
        follow = Follow.due(now).lock("FOR UPDATE SKIP LOCKED").find_by(id: candidate.id, watch: candidate.watch)
        Follows::Check.call(follow, now: now, fingerprint: fingerprint) if follow
      end
    rescue Github::Budget::Low => e
      Follow.where(id: candidate.id).update_all(next_check_at: [ e.resume_at, now + Follow.look_every ].max)
    rescue StandardError => e
      # One bad follow must not stop the others. Try it again at the next interval.
      Rails.logger.error("Follow #{candidate.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
      Follow.where(id: candidate.id).update_all(next_check_at: now + Follow.look_every)
    end
  end
end
