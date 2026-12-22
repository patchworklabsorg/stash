# Starts and stops follows from the timeline page. FollowPolicy holds the rules. A follow that an
# archivist starts belongs to Stash (Follow::STASH_OWNER).
class FollowsController < ApplicationController
  def create
    url = params[:url].to_s
    authorize Follow
    ends_at = ends_on
    return redirect_to timeline_archives_path(url: url), alert: "Pick the day the follow ends." unless ends_at

    follow, = Follow.start!(url: url, owner: Follow::STASH_OWNER, ends_at: ends_at,
      watch: params[:watch], requested_by_sub: current_user.sub)
    if follow.active?
      redirect_to timeline_archives_path(url: url), notice: "Following #{url}."
    else
      redirect_to timeline_archives_path(url: url),
        alert: "Stash's follow of this URL made #{Follow.max_archives} archives, the most one follow can make, so it stays stopped."
    end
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

  # The end of the day the form names, at most FOLLOW_MAX_DAYS from now, or nil when the form
  # names no day.
  def ends_on
    [ Date.iso8601(params[:ends_on].to_s).end_of_day, Follow.max_length.from_now - 1.minute ].min
  rescue Date::Error
    nil
  end
end
