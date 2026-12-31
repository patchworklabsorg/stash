# The archive list, one archive's page, the "archive a URL" form (archivist), "run again"
# (archivist) and delete (admin, with a reason). ArchivePolicy holds the rules.
class ArchivesController < ApplicationController
  # The largest refs.txt that the timeline reads.
  MAX_REFS_BYTES = 2.megabytes

  before_action :set_archive, only: %i[show compare refs rerun destroy]

  def index
    @filter = ArchiveFilter.new(params, zone: helpers.viewer_time_zone)
    @archives = @filter.apply(policy_scope(Archive)).recent.includes(:current_captures).page(page_number)
    # Admins only. A filter other than the search is about archives, so no record matches it.
    @results_count = @filter.beyond_search? ? 0 : policy_scope(ResultRecord).matching(@filter[:q]).count
    @apps = policy_scope(Archive).where.not(client_id: nil).distinct.order(:client_id).pluck(:client_id)
    @followed = Follow.watching.where(normalized_url: @archives.map(&:normalized_url)).distinct.pluck(:normalized_url).to_set
  end

  def show
    authorize @archive
    @captures = @archive.current_captures.includes(artifacts: { file_attachment: :blob })
    earlier = @archive.captures.where.not(id: @captures.map(&:id)).includes(artifacts: { file_attachment: :blob })
    @earlier_runs = earlier.group_by(&:attempt).sort_by { |attempt, _| -attempt }
    @follows = Follow.for_url(@archive.url).order(:created_at).to_a
    # For the delete form: how many other archives have files, when nobody can fetch the original.
    @other_copies = @archive.other_copies.count if @archive.original_lost? && @archive.artifacts.exists?
    @repository = @captures.map { |capture| RepositoryFiles.new(capture) }.find(&:available?)
    @readme = readme_of(@repository)
  end

  # This archive and another one of the same URL (`with`), the older copy on the left.
  def compare
    authorize @archive, :show?
    other = Archive.find_by_public_param!(params[:with])
    authorize other, :show?
    raise ActiveRecord::RecordNotFound if other == @archive || other.normalized_url != @archive.normalized_url

    @comparison = PageComparison.new(@archive, other)
  end

  # Every archive of one URL, newest first, with the follows of the URL.
  def timeline
    authorize Archive, :index?
    @url = params[:url].to_s
    @archives = policy_scope(Archive).for_url(@url).recent.limit(200).to_a
    @follows = Follow.for_url(@url).includes(:last_archive).order(:created_at).to_a
    # A follow's timeline_url is known before its first archive, so a follow alone is enough.
    raise ActiveRecord::RecordNotFound if @archives.empty? && @follows.empty?

    @page_before = page_before(@archives)
    @projects = (@archives + @follows).filter_map { |record| Project.of(record) }.uniq
    @refs_files = Archive.refs_files(@archives.map(&:id))
  end

  # The branches and tags that moved between the archive of the same URL before this one and this
  # one. Each row of the timeline loads it in a frame when it comes into view, because it reads two
  # files from the storage.
  def refs
    authorize @archive, :show?
    earlier = policy_scope(Archive).for_url(@archive.url).where(created_at: ...@archive.created_at)
    after = Archive.refs_files(@archive.id)[@archive.id]
    before_id = earlier.with_repository.recent.pick(:id)
    raise ActiveRecord::RecordNotFound unless after && before_id

    files = [ Archive.refs_files(before_id)[before_id], after ]
    return if files.any? { |file| file.byte_size > MAX_REFS_BYTES }

    before, now = files.map { |file| Capturers::Refs.parse(file.file.download.force_encoding(Encoding::UTF_8).scrub) }
    @changes = now.changes_since(before)
  end

  # A link can fill the form (?url=...&note=...&app=...&project=...), such as the bookmarklet on the
  # help page and the project page. Nothing is saved until the person presses Archive. The
  # follow_offer controller asks for this page again when the URLs change, for the follow offer in it.
  def new
    @archive = Archive.new(url: params[:url].to_s, note: params[:note].to_s, **project_attributes(params))
    authorize @archive
    offer_follow({})
  end

  # Archives the URLs of the form, one on each line (ArchiveBatch). One URL goes to its archive, or
  # back to the form when it is bad. Any other list gets a page with the result of each line. With
  # "Keep watching until", each repository also gets a follow that belongs to Stash (Follows::Watch),
  # also one that has an archive of the last 24 hours and gets no new one.
  def create
    lines = ArchiveBatch.lines(params.require(:archive)[:url])
    attributes = { note: archive_params[:note], requested_by_sub: current_user.sub, **project_attributes(params[:archive]) }
    @archive = Archive.new(url: lines.join("\n"), **attributes)
    authorize @archive
    offer_follow(params[:archive])
    return render :new, status: :unprocessable_content unless form_valid?(lines)

    @batch = ArchiveBatch.new(lines, attributes: attributes, again: again_since, id: params[:batch]).call
    @watch = start_follows(@batch.made + @batch.recent) if @follow_offer[:ticked]
    return render :batch if lines.many? || @batch.recent.any?

    if (made = @batch.made.first)
      flash[:alert] = @watch.problems.values.to_sentence if @watch&.problems&.any?
      follow = @watch&.follows&.first
      redirect_to made, notice: "Archiving #{made.url}#{" and following it until #{helpers.time_with_utc(follow.ends_at)}" if follow}."
    else
      @archive = @batch.refused.first
      render :new, status: :unprocessable_content
    end
  end

  # Runs the captures again as a new attempt. The earlier captures and their files always stay. A
  # partial archive runs its failed captures only, unless the form asks for all (`captures=all`).
  def rerun
    authorize @archive
    failed_only = @archive.status == "partial" && params[:captures] != "all"
    run = Archive.transaction do
      run = @archive.start_rerun!(failed_only: failed_only)
      next unless run

      AuditEvent.create!(actor_sub: current_user.sub, action: "archive.rerun", subject_type: "Archive",
        subject_public_id: @archive.public_id, reason: "run again from the archive page",
        details: run.stringify_keys)
      run
    end
    return redirect_to @archive, alert: "This archive is still running." unless run

    ArchiveJob.perform_later(@archive, **run)
    redirect_to @archive, notice: "Archiving again."
  end

  def destroy
    authorize @archive
    reason = params[:reason].to_s.strip
    if reason.blank?
      return redirect_to @archive, alert: "Give a reason to delete an archive."
    end

    Archive.transaction do
      AuditEvent.create!(actor_sub: current_user.sub, action: "archive.deleted", subject_type: "Archive",
        subject_public_id: @archive.public_id, reason: reason,
        details: { "url" => @archive.url, "artifacts" => @archive.artifacts.map { |a| { "role" => a.role, "filename" => a.filename, "sha256" => a.sha256 } } })
      @archive.destroy!
    end
    redirect_to archives_path, notice: "Deleted the archive of #{@archive.url}."
  end

  private

  # The README comes from storage. The page of an archive must open without it when storage is down.
  def readme_of(repository)
    repository&.readme
  rescue StandardError => e
    logger.error("readme: #{repository.capture.public_id}: #{e.class}: #{e.message}")
    nil
  end

  # For each archive with a page copy: the archive with the copy before it, by archive id.
  def page_before(archives)
    times = PageComparison.times(archives)
    archives.select { |archive| times.key?(archive.id) }.sort_by { |archive| times[archive.id] }
      .each_cons(2).to_h { |before, archive| [ archive.id, before ] }
  end

  def set_archive
    @archive = Archive.find_by_public_param!(params[:id])
  end

  def archive_params
    params.require(:archive).permit(:note)
  end

  # The time on the "archive again" form of the result page, or nil.
  def again_since
    Time.iso8601(params[:again].to_s)
  rescue ArgumentError
    nil
  end

  # The errors that belong to the form and not to one line of its list.
  def form_valid?(lines)
    @archive.errors.add(:url, :blank) if lines.empty?
    if lines.size > ArchiveBatch::LIMIT
      @archive.errors.add(:url, "list has #{lines.size} lines. The limit is #{ArchiveBatch::LIMIT}. Nothing was archived.")
    end
    @archive.errors.add(:note, :too_long, count: Archive::MAX_NOTE) if @archive.note.to_s.length > Archive::MAX_NOTE
    if @follow_offer[:ticked] && @follow_offer[:repositories].any?
      ends_at = follow_ends_at
      @archive.errors.add(:base, "Pick the day the follow ends.") if ends_at.nil?
      @archive.errors.add(:base, "The follow must end in the future.") if ends_at&.past?
    end
    @archive.errors.empty?
  end

  # The locals of the form's follow offer. `values` holds what the person already set.
  def offer_follow(values)
    urls = ArchiveBatch.lines(@archive.url).select { |url| Capturers::Router.kind_for(url) == "repo" }
    @follow_offer = {
      repositories: urls,
      follows: Follow.watching.where(normalized_url: urls.map { |url| UrlNormalizer.call(url) }).order(:ends_at).to_a,
      ticked: values[:follow] == "1",
      day: values[:follow_until].to_s.presence
    }
  end

  # The end of the day that the person picked, or nil.
  def follow_ends_at
    Follow.ends_at_for(@follow_offer[:day], helpers.viewer_time_zone)
  end

  # `archives` are new archives and ArchiveBatch::Recent values. The offer is for repositories only,
  # so a box that was ticked before the URL changed to a page starts nothing.
  def start_follows(archives)
    authorize Follow, :create?
    urls = archives.map(&:url).select { |url| Capturers::Router.kind_for(url) == "repo" }
    Follows::Watch.new(urls, ends_at: follow_ends_at, requested_by_sub: current_user.sub).call
  end

  # The project that the form (or a link to it) names. An archive joins a project of an app through
  # the app's client_id, the same as the archives the app makes. requested_by_sub shows that a person
  # made it. An app that never sent a project is a 400: the form does not offer it.
  def project_attributes(values)
    id = values[:project].to_s.strip.first(Project::MAX_ID)
    return {} if id.empty?

    app = values[:app].presence
    app = nil if app == Follow::STASH_OWNER
    raise ActionController::BadRequest, "unknown app" if app && Project.apps.exclude?(app)

    { client_id: app, reference: { "project" => id } }
  end
end
