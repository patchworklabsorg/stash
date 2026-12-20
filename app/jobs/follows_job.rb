# Looks at every follow that is due (Follows::Check). GoodJob's cron runs it every few minutes
# (config/initializers/good_job.rb). Each follow is locked while it is checked, so two runs at
# the same time never archive one source twice.
class FollowsJob < ApplicationJob
  queue_as :default
  BATCH = 50

  def perform(now: Time.current)
    Follow.due(now).order(:next_check_at).limit(BATCH).ids.each do |id|
      Follow.transaction do
        follow = Follow.due(now).lock("FOR UPDATE SKIP LOCKED").find_by(id: id)
        Follows::Check.call(follow, now: now) if follow
      end
    rescue StandardError => e
      # One bad follow must not stop the others. Try it again at the next interval.
      Rails.logger.error("Follow #{id}: #{e.class}: #{e.message.to_s.first(300)}")
      Follow.where(id: id).update_all(next_check_at: now + Follow.check_every)
    end
  end
end
