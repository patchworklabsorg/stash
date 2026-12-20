module Api
  module V1
    # Can Stash read the source at a URL? See docs/api.md, "Check access first".
    #
    #   GET /api/v1/access?url=...
    class AccessController < BaseController
      def show
        url = params[:url].to_s
        return render json: { error: "url_required" }, status: :unprocessable_content if url.blank?

        check = Github::AccessCheck.new.call(url)
        render json: { url: url, result: check.result, bot: (Capturers::GithubToken::BOT if Capturers::GithubToken.value), hint: check.hint }
      end
    end
  end
end
