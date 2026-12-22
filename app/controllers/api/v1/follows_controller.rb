module Api
  module V1
    # Follows for patch apps: Stash archives a URL again and again until the follow ends. See
    # docs/api.md for the contract and Follow for the model.
    #
    #   POST   /api/v1/follows           start a follow, or renew the caller's follow of the URL
    #   GET    /api/v1/follows/:id       one follow
    #   GET    /api/v1/follows?url=...   the follows of a URL
    #   DELETE /api/v1/follows/:id       stop a follow (the owner only)
    class FollowsController < BaseController
      include FollowRequests

      MAX_BODY_BYTES = 16.kilobytes

      def index
        url = params[:url].to_s
        return render json: { error: "url_required" }, status: :unprocessable_content if url.blank?

        follows = Follow.for_url(url).includes(:last_archive).order(created_at: :desc).limit(50)
        render json: { follows: follows.map { |f| FollowSerializer.new(f).as_json } }
      end

      def show
        render json: FollowSerializer.new(Follow.find_by_public_param!(params[:id])).as_json
      end

      def create
        if request.content_length.to_i > MAX_BODY_BYTES
          return render json: { error: "payload_too_large" }, status: :content_too_large
        end

        return render json: { error: "client_not_allowed" }, status: :forbidden unless owner_allowed?

        body = parse_body
        ends_at = parse_ends_at(body["ends_at"])
        follow, created = Follow.start!(url: body["url"].to_s, owner: current_client_id,
          reference: body["reference"].is_a?(Hash) ? body["reference"] : {}, ends_at: ends_at, watch: body["watch"])
        render json: FollowSerializer.new(follow).as_json, status: created ? :created : :ok
      rescue BadEndTime => e
        render_invalid([ e.message ])
      rescue ActiveRecord::RecordInvalid => e
        render_invalid(e.record.errors.full_messages)
      end

      def destroy
        follow = Follow.find_by_public_param!(params[:id])
        return render json: { error: "client_not_allowed" }, status: :forbidden unless owner_allowed?
        return render json: { error: "not_owner" }, status: :forbidden unless follow.owner == current_client_id

        follow.stop!("requested")
        render json: FollowSerializer.new(follow).as_json
      end

      private

      def parse_body
        value = JSON.parse(request.raw_post.to_s)
        value.is_a?(Hash) ? value : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
