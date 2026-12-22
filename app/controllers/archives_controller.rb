# The archive list, one archive's page, the "archive a URL" form (archivist), "run again"
# (archivist) and delete (admin, with a reason). ArchivePolicy holds the rules.
class ArchivesController < ApplicationController
  # The largest refs.txt that the timeline reads.
  MAX_REFS_BYTES = 2.megabytes

  before_action :set_archive, only: %i[show refs rerun destroy]

  def index
    @filter = ArchiveFilter.new(params)
    @archives = @filter.apply(policy_scope(Archive)).recent.includes(:current_captures).page(params[:page])
    @apps = policy_scope(Archive).where.not(client_id: nil).distinct.order(:client_id).pluck(:client_id)
  end

  def show
    authorize @archive
    @captures = @archive.current_captures.includes(artifacts: { file_attachment: :blob })
    earlier = @archive.captures.where.not(id: @captures.map(&:id)).includes(artifacts: { file_attachment: :blob })
    @earlier_runs = earlier.group_by(&:attempt).sort_by { |attempt, _| -attempt }
    # For the delete form: how many other archives have files, when nobody can fetch the original.
    @other_copies = @archive.other_copies.count if @archive.original_lost? && @archive.artifacts.exists?
    @repository = @captures.map { |capture| RepositoryFiles.new(capture) }.find(&:available?)
    @readme = readme_of(@repository)
  end

  # Every archive of one URL, newest first, with the follows of the URL.
  def timeline
    authorize Archive, :index?
    @url = params[:url].to_s
    @archives = policy_scope(Archive).for_url(@url).recent.limit(200).to_a
    @follows = Follow.for_url(@url).includes(:last_archive).order(:created_at).to_a
    # A follow's timeline_url is known before its first archive, so a follow alone is enough.
    raise ActiveRecord::RecordNotFound if @archives.empty? && @follows.empty?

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
  # help page and the project page. Nothing is saved until the person presses Archive.
  def new
    @archive = Archive.new(url: params[:url].to_s, note: params[:note].to_s, **project_attributes(params))
    authorize @archive
  end

  # Archives the URLs of the form, one on each line (ArchiveBatch). One URL goes to its archive, or
  # back to the form when it is bad. Any other list gets a page with the result of each line.
  def create
    lines = ArchiveBatch.lines(params.require(:archive)[:url])
    attributes = { note: archive_params[:note], requested_by_sub: current_user.sub, **project_attributes(params[:archive]) }
    @archive = Archive.new(url: lines.join("\n"), **attributes)
    authorize @archive
    return render :new, status: :unprocessable_content unless form_valid?(lines)

    @batch = ArchiveBatch.new(lines, attributes: attributes, again: again_since, id: params[:batch]).call
    return render :batch if lines.many? || @batch.recent.any?

    if (made = @batch.made.first)
      redirect_to made, notice: "Archiving #{made.url}."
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
    @archive.errors.empty?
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
