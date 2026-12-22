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
    class ArchivesController < BaseController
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
        reference = body["reference"].is_a?(Hash) ? body["reference"] : {}
        archive = Archive.new(url: body["url"].to_s, note: body["note"].to_s.presence, reference: reference,
          client_id: current_client_id)

        existing = existing_for(archive)
        return render json: ArchiveSerializer.new(existing).as_json, status: :ok if existing

        if archive.save
          ArchiveJob.perform_later(archive)
          render json: ArchiveSerializer.new(archive).as_json, status: :created
        else
          render json: { error: "invalid", details: archive.errors.full_messages }, status: :unprocessable_content
        end
      rescue ActiveRecord::RecordNotUnique
        existing = existing_for(archive)
        render json: ArchiveSerializer.new(existing).as_json, status: :ok
      end

      private

      # Kept below the largest offset that Postgres takes.
      def page_number
        params[:page].to_s.to_i.clamp(1, 1_000_000)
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
