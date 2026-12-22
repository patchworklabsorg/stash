module ApplicationHelper
  # True on the staging deployment. That is RAILS_ENV=staging, or STASH_ENVIRONMENT=staging for
  # a deployment that runs with another Rails environment. Production never matches.
  def staging_environment?
    Rails.env.staging? || ENV["STASH_ENVIRONMENT"] == "staging"
  end

  # The badge tone of each status word (internal-docs design/tokens.md: state uses the semantic
  # tones). The badge always shows the word too, so the color never carries the meaning alone.
  STATUS_TONES = {
    "done" => :success,
    "running" => :info,
    "queued" => :neutral,
    "partial" => :warning,
    "skipped" => :outline,
    "failed" => :danger
  }.freeze

  def status_badge(status)
    return "" if status.blank?

    badge status.to_s, tone: STATUS_TONES.fetch(status.to_s, :neutral)
  end

  # What made an archive: a follow, a person on a Stash page, or a patch app's request.
  def archive_source(archive)
    if archive.follow_id then "follow"
    elsif archive.requested_by_sub then "person"
    else "request"
    end
  end

  # The commit an archive holds. When the archive of the same URL before it holds another commit, a
  # GitHub repository also gets a link to the changes between the two.
  def revision_change(archive, previous_revision)
    return if archive.revision.blank?

    repo = Capturers::Router.github_repo(archive.url)
    change =
      if previous_revision == archive.revision
        tag.span("same as before", class: "text-xs text-ink-faint")
      elsif previous_revision && repo
        external_link("changes", "https://github.com/#{repo.join("/")}/compare/#{previous_revision}...#{archive.revision}")
      end
    safe_join([ tag.code(archive.revision.first(12), class: "code-chip"), change ].compact, " ")
  end
end
