# The JSON shape of a follow in the API. Public ids only.
class FollowSerializer
  include Rails.application.routes.url_helpers

  def initialize(follow)
    @follow = follow
  end

  def as_json(*)
    f = @follow
    {
      id: f.public_id,
      state: f.state,
      url: f.url,
      normalized_url: f.normalized_url,
      reference: f.reference,
      watch: f.watch,
      ends_at: f.ends_at&.iso8601,
      stopped_at: f.stopped_at&.iso8601,
      stop_reason: f.stop_reason,
      next_check_at: f.active? ? f.next_check_at&.iso8601 : nil,
      last_checked_at: f.last_checked_at&.iso8601,
      last_unchanged_at: f.last_unchanged_at&.iso8601,
      archives_count: f.archives_count,
      last_archive_id: f.last_archive&.public_id,
      created_at: f.created_at&.iso8601,
      timeline_url: timeline_archives_url(url: f.url, host: default_host)
    }
  end

  private

  def default_host
    Rails.application.routes.default_url_options[:host] || "localhost:3000"
  end
end
