# Starts follows from the timeline page and the archive page, and stops them from the timeline page.
# FollowPolicy holds the rules. A follow that an archivist starts belongs to Stash
# (Follow::STASH_OWNER).
class FollowsController < ApplicationController
  def create
    url = params[:url].to_s
    authorize Follow
    ends_at = Follow.ends_at_for(params[:ends_on], helpers.viewer_time_zone)
    return back_to(url, alert: "Pick the day the follow ends.") unless ends_at

    follow, = Follow.start!(url: url, owner: Follow::STASH_OWNER, ends_at: ends_at,
      watch: params[:watch], requested_by_sub: current_user.sub)
    back_to(url, **(follow.active? ? { notice: "Following #{url} until #{helpers.time_with_utc(follow.ends_at)}." } : { alert: Follows::Watch.limit_reached }))
  rescue ActiveRecord::RecordInvalid => e
    back_to(url, alert: "Could not follow: #{e.record.errors.full_messages.to_sentence}.")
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

  # The page the form was on: the timeline or the archive page.
  def back_to(url, **flash)
    redirect_back_or_to timeline_archives_path(url: url), allow_other_host: false, **flash
  end
end
