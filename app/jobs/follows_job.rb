# Looks at every follow that is due (Follows::Check). GoodJob's cron runs it every few minutes
# (config/initializers/good_job.rb).
#
# The fingerprint (a GitHub API call) is read before the follow is locked, so a slow GitHub never
# holds the row while Krater stops or renews the follow. Then the follow is locked and checked
# again: two runs at the same time never archive one source twice.
class FollowsJob < ApplicationJob
  queue_as :default
  BATCH = 50

  def perform(now: Time.current)
    Follow.due(now).order(:next_check_at).limit(BATCH).each do |candidate|
      fingerprint = Follows::Fingerprint.for(candidate)
      Follow.transaction do
        follow = Follow.due(now).lock("FOR UPDATE SKIP LOCKED").find_by(id: candidate.id)
        Follows::Check.call(follow, now: now, fingerprint: fingerprint) if follow
      end
    rescue StandardError => e
      # One bad follow must not stop the others. Try it again at the next interval.
      Rails.logger.error("Follow #{candidate.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
      Follow.where(id: candidate.id).update_all(next_check_at: now + Follow.check_every)
    end
  end
end
