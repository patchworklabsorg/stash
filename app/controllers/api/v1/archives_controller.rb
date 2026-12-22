module Api
  module V1
    # The archive API for patch apps. See docs/api.md for the contract.
    #
    #   POST /api/v1/archives            archive a URL
    #   GET  /api/v1/archives/:id        one archive, with its captures and artifacts
    #   GET  /api/v1/archives?url=...    the archives of a URL, newest first. ArchiveFilter has the
    #                                    other filters; the call needs the URL or one of them
    #
    # A POST with a `reference.submission` is idempotent per client: a second POST with the same
    # submission and the same normalized URL returns the first archive with 200.
    #
    # A POST with a `follow` also starts a follow of the URL that belongs to the caller, or renews
    # it, as POST /api/v1/follows does. An idempotent second POST leaves the follow as it is.
    class ArchivesController < BaseController
      include FollowRequests

      MAX_BODY_BYTES = 16.kilobytes
      PER_PAGE = 50

      def index
        filter = ArchiveFilter.new(params)
        # A blank `url` is a caller's mistake, also next to a filter: the answer would be the
        # archives of every URL.
        if params[:url].blank? && (params.key?(:url) || !filter.any?)
          return render json: { error: "url_required" }, status: :unprocessable_content
        end
        unless filter.valid?
          details = filter.errors.map { |name| "#{name} has a value that is not valid" }
          return render json: { error: "invalid", details: details }, status: :unprocessable_content
        end

        archives = filter.apply(Archive.all)
        archives = archives.for_url(params[:url].to_s) if params[:url].present?
        archives = archives.recent.includes(current_captures: { artifacts: { file_attachment: :blob } }).page(page_number).per(PER_PAGE)
        render json: { archives: archives.map { |a| ArchiveSerializer.new(a).as_json }, total: archives.total_count }
      end

      def show
        archive = Archive.includes(current_captures: { artifacts: { file_attachment: :blob } }).find_by_public_param!(params[:id])
        render json: ArchiveSerializer.new(archive).as_json
      end

      def create
        if request.content_length.to_i > MAX_BODY_BYTES
          return render json: { error: "payload_too_large" }, status: :content_too_large
        end

        body = parse_body
        wants_follow = !body["follow"].nil?
        if wants_follow
          return render_invalid([ "Follow must be an object" ]) unless body["follow"].is_a?(Hash)
          return render json: { error: "client_not_allowed" }, status: :forbidden unless owner_allowed?

          ends_at = parse_ends_at(body["follow"]["ends_at"])
        end
        reference = body["reference"].is_a?(Hash) ? body["reference"] : {}
        archive = Archive.new(url: body["url"].to_s, note: body["note"].to_s.presence, reference: reference,
          client_id: current_client_id)

        existing = existing_for(archive)
        if existing
          follow = follow_of(archive) || start_follow(archive, ends_at, body["follow"]["watch"]) if wants_follow
          return render_archive(existing, follow, status: :ok)
        end

        # Both are saved, or neither.
        saved = Archive.transaction do
          follow = start_follow(archive, ends_at, body["follow"]["watch"]) if wants_follow && archive.valid?
          archive.save || raise(ActiveRecord::Rollback)
        end
        if saved
          ArchiveJob.perform_later(archive)
          render_archive(archive, follow, status: :created)
        else
          render_invalid(archive.errors.full_messages)
        end
      rescue BadEndTime => e
        render_invalid([ e.message ])
      rescue ActiveRecord::RecordInvalid => e
        render_invalid(e.record.errors.full_messages)
      rescue ActiveRecord::RecordNotUnique
        # Another request with the same submission was first, and this one saved nothing.
        existing = existing_for(archive)
        follow = follow_of(archive) || start_follow(archive, ends_at, body["follow"]["watch"]) if wants_follow
        render_archive(existing, follow, status: :ok)
      end

      private

      # Kept below the largest offset that Postgres takes.
      def page_number
        params[:page].to_s.to_i.clamp(1, 1_000_000)
      end

      # `follow` is in the answer only when the request asked for one.
      def render_archive(archive, follow, status:)
        body = ArchiveSerializer.new(archive).as_json
        body[:follow] = FollowSerializer.new(follow).as_json if follow
        render json: body, status: status
      end

      # The caller's follow of the archive's URL and project, in any state, or nil.
      def follow_of(archive)
        Follow.for_url(archive.url).find_by(owner: current_client_id, reference_key: Follow.reference_key_from(archive.reference))
      end

      def start_follow(archive, ends_at, watch)
        Follow.start!(url: archive.url, owner: current_client_id, reference: archive.reference, ends_at: ends_at, watch: watch).first
      end

      def existing_for(archive)
        archive.valid?
        return nil if archive.submission_ref.blank? || archive.normalized_url.blank?

        Archive.find_by(client_id: current_client_id, submission_ref: archive.submission_ref, normalized_url: archive.normalized_url)
      end

      def parse_body
        value = JSON.parse(request.raw_post.to_s)
        value.is_a?(Hash) ? value : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
