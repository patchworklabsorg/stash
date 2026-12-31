module Api
  module V1
    # The results that a patch app keeps of a completed project, for staff only (ResultRecord). See
    # docs/api.md for the contract.
    #
    #   PUT    /api/v1/results/:project   make the caller's record of the project, or replace it
    #   DELETE /api/v1/results/:project   remove it
    #
    # `project` is the caller's own project id. A caller reaches its own records only, and no call
    # reads one: a record is for Stash's admins.
    class ResultsController < BaseController
      include FollowRequests

      # Below the 10 MB that nginx takes on the host, so the caller gets this answer and not nginx's.
      MAX_BODY_BYTES = 8.megabytes

      before_action { render json: { error: "client_not_allowed" }, status: :forbidden unless owner_allowed? }

      def update
        if request.content_length.to_i > MAX_BODY_BYTES
          return render json: { error: "payload_too_large" }, status: :content_too_large
        end

        body = parse_body
        record, created = ResultRecord.store!(client_id: current_client_id, project: project_id,
          url: body["url"].to_s, reference: body.fetch("reference", {}), files: body["files"])
        render json: ResultRecordSerializer.new(record).as_json, status: created ? :created : :ok
      rescue ActiveRecord::RecordInvalid => e
        render_invalid(e.record.errors.full_messages)
      end

      def destroy
        ResultRecord.without_files.find_by!(client_id: current_client_id, project: project_id).destroy!
        head :no_content
      end

      private

      # Without the null bytes that Postgres refuses. Not from `params`: that parses the body, and Rails
      # answers malformed JSON with an HTML 400 before parse_body can.
      def project_id
        request.path_parameters[:project].delete("\0")
      end
    end
  end
end
