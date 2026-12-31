# The results that patch apps keep of completed projects (ResultRecord), for admins. Read-only: the
# app that made a record changes and removes it.
class ResultsController < ApplicationController
  FILES_PER_PAGE = 100

  # Before the lookup, so the answer is the same for a record that exists and one that does not.
  before_action { authorize ResultRecord, :index? }

  def index
    @q = params[:q].delete("\0").strip.presence if params[:q].is_a?(String)
    @records = policy_scope(ResultRecord).without_files.matching(@q).recent.page(params[:page])
  end

  def show
    @record = policy_scope(ResultRecord).find_by_public_param!(params[:id])
    @files = Kaminari.paginate_array(@record.files).page(params[:page]).per(FILES_PER_PAGE)
  end
end
