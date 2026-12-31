# One project of one patch app: its URLs, and one timeline of all its archives. A project is not a
# record (Project), and the page is a list of archives, so ArchivePolicy holds the rules.
class ProjectsController < ApplicationController
  def show
    authorize Archive, :index?
    @project = Project.new(app: params[:app].to_s, id: params[:project].to_s)
    archives = policy_scope(@project.archives)
    @archives = archives.order(created_at: :desc, id: :desc).page(page_number).per(50)
    @follows = @project.follows.index_by(&:normalized_url)
    @newest = archives.select("DISTINCT ON (archives.normalized_url) archives.*")
      .order(:normalized_url, created_at: :desc, id: :desc).index_by(&:normalized_url)
    # A follow is there before its first archive, so a follow alone is enough.
    # Nothing for a person who is not an admin, so they get the same 404 with and without a record.
    @result = policy_scope(@project.results).without_files.first
    raise ActiveRecord::RecordNotFound if @newest.empty? && @follows.empty? && @result.nil?

    @previous_revisions = previous_revisions(archives)
    @screenshots = screenshots
  end

  private

  # The first screenshot or poster of each archive on this page, by archive id, from the newest
  # attempt that has one (the last row wins in index_by). A failed capture can hold the screenshot of
  # an error page, so a done one goes before it. The captures stay out of memory: their logs can be large.
  def screenshots
    Artifact.joins(:capture).where(role: "screenshot", captures: { archive_id: @archives.map(&:id) })
      .order(Arel.sql("captures.status = 'done', captures.attempt, captures.position DESC")).select("artifacts.*, captures.archive_id").index_by(&:archive_id)
  end

  # For each archive on this page with a commit: the commit of the archive of the same URL before
  # it, by archive id. That archive can be on the next page.
  def previous_revisions(archives)
    archives.where(normalized_url: @archives.map(&:normalized_url).uniq).where.not(revision: nil)
      .order(:created_at, :id).pluck(:normalized_url, :id, :revision)
      .group_by(&:first).values
      .flat_map { |copies| copies.each_cons(2).map { |before, copy| [ copy[1], before[2] ] } }.to_h
  end
end
