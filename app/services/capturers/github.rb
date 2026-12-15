require "net/http"

module Capturers
  # What GitHub knows about a repository, from its REST API: the repository record, the README,
  # the releases, the last 100 commits and the contributors. All of it goes into github.json
  # (metadata), and the README also into README.md as served (metadata).
  #
  # GITHUB_TOKEN raises the rate limit from 60 to 5000 requests an hour. It is optional.
  class Github < Base
    API = "https://api.github.com".freeze
    MAX_REDIRECTS = 3

    def call
      owner, repo = Router.github_repo(url)
      raise Skip, "not a GitHub repository URL" unless owner

      record = {
        "captured_at" => Time.current.iso8601,
        "repository" => get("/repos/#{owner}/#{repo}"),
        "releases" => get("/repos/#{owner}/#{repo}/releases?per_page=100"),
        "commits" => get("/repos/#{owner}/#{repo}/commits?per_page=100", allow_empty: true),
        "contributors" => get("/repos/#{owner}/#{repo}/contributors?per_page=100", allow_empty: true)
      }
      readme = get("/repos/#{owner}/#{repo}/readme", raw: true, allow_missing: true)
      record["readme_present"] = readme.present?
      write_json("github.json", record)
      outputs = [ output("metadata", "github.json", content_type: "application/json") ]
      if readme
        ::File.binwrite(path("README.md"), readme)
        outputs << output("metadata", "README.md", content_type: "text/markdown")
      end
      outputs
    end

    private

    # A renamed or moved repository answers 301 with a new API URL. get follows up to
    # MAX_REDIRECTS of those, and only to api.github.com.
    def get(route, raw: false, allow_missing: false, allow_empty: false, redirects: 0)
      uri = URI("#{API}#{route}")
      request = Net::HTTP::Get.new(uri)
      request["Accept"] = raw ? "application/vnd.github.raw+json" : "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = Download::USER_AGENT
      request["Authorization"] = "Bearer #{ENV["GITHUB_TOKEN"]}" if ENV["GITHUB_TOKEN"].present?
      log("GET #{uri.path}")
      response = Download.start(uri) { |http| http.request(request) }
      case response
      when Net::HTTPSuccess then raw ? response.body : JSON.parse(response.body)
      when Net::HTTPMovedPermanently, Net::HTTPFound, Net::HTTPTemporaryRedirect, Net::HTTPPermanentRedirect
        target = redirect_route(response["location"])
        raise ToolFailed, "GitHub answered #{response.code} for #{uri.path} with no usable Location" unless target
        raise ToolFailed, "GitHub redirected more than #{MAX_REDIRECTS} times for #{uri.path}" if redirects >= MAX_REDIRECTS

        log("GitHub moved #{uri.path} to #{target.split("?").first}")
        get(target, raw: raw, allow_missing: allow_missing, allow_empty: allow_empty, redirects: redirects + 1)
      when Net::HTTPNotFound
        return nil if allow_missing
        # GitHub answers 404 for a private repository too, so the owner is the one to ask.
        error = NotPublic.new("GitHub answered 404 for #{uri.path}: the repository is private or gone. " \
                              "Ask the owner to make it public, then run the archive again.")
        error.http_status = 404
        raise error
      when Net::HTTPNoContent, Net::HTTPAccepted, Net::HTTPConflict
        # 409 is an empty repository: it has no commits to list.
        return [] if allow_empty
        raise ToolFailed, "GitHub answered #{response.code} for #{uri.path}"
      when Net::HTTPUnauthorized
        # Public repositories need no token, so a 401 means GITHUB_TOKEN is bad, not the source.
        raise ToolFailed, "GitHub rejected GITHUB_TOKEN (401). Fix the token in the env file, then run the archive again."
      when Net::HTTPForbidden, Net::HTTPTooManyRequests
        raise Capturers.http_error(response.code, "GitHub answered #{response.code} for #{uri.path}: " \
                                                  "the API rate limit, or an abuse block. Run the archive again later.")
      else
        raise Capturers.http_error(response.code, "GitHub answered #{response.code} for #{uri.path}")
      end
    rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
      raise ToolFailed, "could not reach GitHub: #{e.class}"
    rescue JSON::ParserError
      raise ToolFailed, "GitHub answered with malformed JSON"
    end

    # The path and query of a Location on api.github.com under /repos/ or /repositories/, or nil
    # for any other place.
    def redirect_route(location)
      return nil if location.blank?

      target = URI.join(API, location.to_s)
      return nil unless target.is_a?(URI::HTTPS) && target.host == URI(API).host
      return nil unless target.path.start_with?("/repos/", "/repositories/")

      target.request_uri
    rescue URI::InvalidURIError
      nil
    end
  end
end
