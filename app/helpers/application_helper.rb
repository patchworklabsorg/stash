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
    "failed" => :danger,
    "pending" => :info,
    "delivered" => :success
  }.freeze

  def status_badge(status)
    return "" if status.blank?

    badge status.to_s, tone: STATUS_TONES.fetch(status.to_s, :neutral)
  end

  KIND_ICONS = {
    "page" => :globe, "repo" => :git_branch, "document" => :file_text, "video" => :video, "gallery" => :images, "file" => :file
  }.freeze

  # A kind is a category and not a state, so it has a patch tone.
  def kind_badge(kind)
    badge kind, tone: :violet, icon: KIND_ICONS.fetch(kind)
  end

  SOURCE_LABELS = { "gone" => "original is gone", "not_public" => "original is gone or private" }.freeze

  # A badge when the original of an archive cannot be read any more. Nothing for the other states.
  def source_badge(archive)
    return unless archive.original_lost?

    badge SOURCE_LABELS.fetch(archive.source_state), tone: :warning, icon: :unlink,
      title: "Last checked #{time_text(archive.source_checked_at)}"
  end

  # What made an archive: a follow, a person on a Stash page, or a patch app's request.
  def archive_source(archive)
    if archive.follow_id then "follow"
    elsif archive.requested_by_sub then "person"
    else "request"
    end
  end

  # Why a follow kept this copy of a page, or nil.
  def follow_reason(archive)
    archive.follow_reason&.tr("_", " ")
  end

  # The day field of a new follow, in days of the reader. The default end is FOLLOW_DEFAULT_DAYS from now.
  def follow_until_field(form, name, value: nil, **options)
    today = Time.current.in_time_zone(viewer_time_zone).to_date
    form.date_field name, value: value || (today + Follow.default_length).iso8601, min: today.tomorrow.iso8601,
      max: (today + Follow.max_length - 1.day).iso8601, required: true, class: "field", **options
  end

  # Until when Stash follows a URL, and when it looks next.
  def follow_schedule(follow)
    safe_join([
      "until ", time_label(follow.ends_at),
      ", next look ", time_label(follow.next_check_at, :datetime)
    ])
  end

  # Who a follow belongs to: Stash, with the person who started it, or a patch app.
  def follow_owner(follow)
    stash = follow.owner == Follow::STASH_OWNER
    safe_join([ "by #{stash ? "Stash" : "app"} ", tag.code(stash ? follow.requested_by_sub : follow.owner, class: "code-chip") ])
  end

  # The commit an archive holds. When the archive of the same URL before it holds another commit, a
  # repository on a host that GitRemote knows also gets a link to the changes between the two.
  def revision_change(archive, previous_revision)
    return if archive.revision.blank?

    change =
      if previous_revision == archive.revision
        tag.span("same as before", class: "text-xs text-ink-faint")
      elsif previous_revision && (url = Capturers::GitRemote.compare_url(archive.url, previous_revision, archive.revision))
        external_link("changes", url)
      end
    safe_join([ tag.code(archive.revision.first(12), class: "code-chip"), change ].compact, " ")
  end

  # One labelled select of the archive list's filters. The first option, "any", is blank. A
  # value that is not in the list (an app with no archive left) stays selected.
  def filter_select(form, name, label, choices)
    selected = @filter[name]
    choices += [ selected ] if selected && choices.none? { |choice| Array(choice).last == selected }
    tag.div(class: "field-group") do
      form.label(name, label, class: "field-label") +
        form.select(name, options_for_select(choices, selected), { include_blank: "any" }, class: "field")
    end
  end

  # One labelled text or date field of the archive list's filters.
  def filter_field(name, label, type: "text", value: @filter[name], **options)
    # A date field cannot show a time, and would drop it from the next search.
    type = "text" if type == "date" && value && !value.match?(ArchiveFilter::DATE)
    id = "filter_#{name.parameterize(separator: "_")}"
    tag.div(class: "field-group") do
      label_tag(id, label, class: "field-label") +
        text_field_tag(name, value, id: id, type: type, class: "field", autocomplete: "off", **options)
    end
  end

  # The timeline's frame for the branches and tags that moved (archives/refs). Not dom_id: that
  # shows the primary key.
  def refs_frame_id(archive)
    "refs_#{archive.encoded_id}"
  end

  # The most names the timeline shows for one kind of change.
  MAX_REF_NAMES = 20
  REF_CHANGE_LABELS = {
    branches_added: "New branches", branches_moved: "Branches moved", branches_removed: "Branches removed",
    tags_added: "New tags", tags_moved: "Tags moved", tags_removed: "Tags removed"
  }.freeze

  # The ref names of one kind of change (Capturers::Refs::Changes). A moved branch links to the
  # commits between its two heads, on a host that GitRemote knows.
  def ref_names(archive, kind, refs)
    names = refs.first(MAX_REF_NAMES).map do |name, value|
      url = Capturers::GitRemote.compare_url(archive.url, *value) if kind == :branches_moved
      chip = tag.code(name, class: "code-chip break-all")
      url ? external_link(chip, url) : chip
    end
    names << "and #{refs.size - MAX_REF_NAMES} more" if refs.size > MAX_REF_NAMES
    safe_join(names, " ")
  end
end
