# The archive list, one archive's page, the "archive a URL" form (archivist), "run again"
# (archivist) and delete (admin, with a reason). ArchivePolicy holds the rules.
class ArchivesController < ApplicationController
  before_action :set_archive, only: %i[show rerun destroy]

  def index
    @term = params[:q].to_s
    @archives = policy_scope(Archive).recent.matching(@term).includes(:captures).page(params[:page])
  end

  def show
    authorize @archive
    @captures = @archive.captures.includes(artifacts: { file_attachment: :blob })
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
  end

  # A link can fill the form (?url=...&note=...&app=...&project=...), such as the bookmarklet on the
  # help page and the project page. Nothing is saved until the person presses Archive.
  def new
    @archive = Archive.new(url: params[:url].to_s, note: params[:note].to_s, **project_attributes(params))
    authorize @archive
  end

  def create
    @archive = Archive.new(archive_params.merge(requested_by_sub: current_user.sub, **project_attributes(params[:archive])))
    authorize @archive
    if @archive.save
      ArchiveJob.perform_later(@archive)
      redirect_to @archive, notice: "Archiving #{@archive.url}."
    else
      render :new, status: :unprocessable_content
    end
  end

  # Runs every capture of the archive again. Old artifacts stay until the new ones are stored.
  def rerun
    authorize @archive
    Archive.transaction do
      @archive.captures.destroy_all
      @archive.update!(status: "queued", completed_at: nil, revision: nil,
        previous_revision: nil, history: nil, default_branch: nil)
      AuditEvent.create!(actor_sub: current_user.sub, action: "archive.rerun", subject_type: "Archive",
        subject_public_id: @archive.public_id, reason: "run again from the archive page")
    end
    ArchiveJob.perform_later(@archive)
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

  def set_archive
    @archive = Archive.find_by_public_param!(params[:id])
  end

  def archive_params
    params.require(:archive).permit(:url, :note)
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
