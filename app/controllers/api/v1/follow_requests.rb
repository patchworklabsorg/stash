module Api
  module V1
    # What the two calls that start a follow share: POST /api/v1/follows, and POST
    # /api/v1/archives with a `follow`.
    module FollowRequests
      MAX_BODY_BYTES = 16.kilobytes

      # The `ends_at` of a request is not a time.
      class BadEndTime < StandardError
        def initialize = super("Ends at is not an ISO 8601 time")
      end

      private

      # The JSON object in the body, or {} when the body is anything else.
      def parse_body
        value = JSON.parse(request.raw_post.to_s)
        value.is_a?(Hash) ? value : {}
      rescue JSON::ParserError
        {}
      end

      # A follow belongs to the caller's client_id. A token without one ("unknown") would share
      # its follows with every other such token, and "stash" is the owner of the archivists'
      # follows.
      def owner_allowed?
        [ "unknown", Follow::STASH_OWNER ].exclude?(current_client_id)
      end

      # A Time, or nil when the request gives no end time.
      def parse_ends_at(value)
        return nil if value.blank?
        raise BadEndTime unless value.is_a?(String)

        Time.iso8601(value)
      rescue ArgumentError
        raise BadEndTime
      end

      def render_invalid(details)
        render json: { error: "invalid", details: details }, status: :unprocessable_content
      end
    end
  end
end
