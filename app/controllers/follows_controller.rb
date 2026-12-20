# Starts and stops follows from the timeline page. FollowPolicy holds the rules. A follow that an
# archivist starts belongs to Stash (Follow::STASH_OWNER).
class FollowsController < ApplicationController
  def create
    url = params[:url].to_s
    authorize Follow
    Follow.start!(url: url, owner: Follow::STASH_OWNER, ends_at: ends_on, requested_by_sub: current_user.sub)
    redirect_to timeline_archives_path(url: url), notice: "Following #{url}."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to timeline_archives_path(url: url), alert: "Could not follow: #{e.record.errors.full_messages.to_sentence}."
  end

  def destroy
    follow = Follow.find_by_public_param!(params[:id])
    authorize follow
    policy = policy(follow)
    reason = params[:reason].to_s.strip
    if policy.needs_reason? && reason.blank?
      return redirect_to timeline_archives_path(url: follow.url), alert: "Give a reason to stop an app's follow."
    end

    Follow.transaction do
      follow.stop!("requested")
      if policy.needs_reason?
        AuditEvent.create!(actor_sub: current_user.sub, action: "follow.stopped", subject_type: "Follow",
          subject_public_id: follow.public_id, reason: reason, details: { "url" => follow.url, "owner" => follow.owner })
      end
    end
    redirect_to timeline_archives_path(url: follow.url), notice: "Stopped following #{follow.url}."
  end

  private

  # The last second of the day the form names, or nil for the default length.
  def ends_on
    Date.iso8601(params[:ends_on].to_s).end_of_day
  rescue Date::Error
    nil
  end
end
