require "net/http"

module Capturers
  # What GitHub knows about a repository, from its REST API: the repository record, the README,
  # the releases, the last 100 commits and the contributors. All of it goes into github.json
  # (metadata), and the README also into README.md as served (metadata).
  #
  # With GITHUB_TOKEN (GithubToken), it also reads the private repositories that pwlbot can read,
  # and the rate limit goes from 60 to 5000 requests an hour. The token is optional.
  class Github < Base
    API = "https://api.github.com".freeze
    MAX_REDIRECTS = 3

    def call
      owner, repo = Router.github_repo(url)
      raise Skip, "not a GitHub repository URL" unless owner

      record = {
        "captured_at" => Time.current.iso8601,
        "repository" => repository(owner, repo),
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

    # The repository record. On a 404, pwlbot may have an invitation to the repository that it
    # has not accepted yet: accept it (::Github::Invitations) and ask once more.
    def repository(owner, repo)
      get("/repos/#{owner}/#{repo}")
    rescue NotPublic
      raise unless ::Github::Invitations.accept(owner, repo)

      log("GitHub: accepted the invitation of #{GithubToken::BOT} to #{owner}/#{repo}")
      get("/repos/#{owner}/#{repo}")
    end

    # A renamed or moved repository answers 301 with a new API URL. get follows up to
    # MAX_REDIRECTS of those, and only to api.github.com.
    def get(route, raw: false, allow_missing: false, allow_empty: false, redirects: 0)
      uri = URI("#{API}#{route}")
      request = Net::HTTP::Get.new(uri)
      request["Accept"] = raw ? "application/vnd.github.raw+json" : "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = Download::USER_AGENT
      request["Authorization"] = "Bearer #{GithubToken.value}" if GithubToken.value
      log("GET #{uri.path}")
      response = Download.start(uri) { |http| http.request(request) }
      case response
      # Before HTTPSuccess, which 202 and 204 are too.
      when Net::HTTPNoContent, Net::HTTPConflict
        # An empty repository: 409 for its commits, 204 for its contributors.
        return [] if allow_empty
        raise ToolFailed, "GitHub answered #{response.code} for #{uri.path}"
      when Net::HTTPAccepted
        raise ToolFailed, "GitHub is still computing #{uri.path} (202). Run the archive again later."
      when Net::HTTPSuccess then raw ? response.body : JSON.parse(response.body)
      when Net::HTTPMovedPermanently, Net::HTTPFound, Net::HTTPTemporaryRedirect, Net::HTTPPermanentRedirect
        target = redirect_route(response["location"])
        raise ToolFailed, "GitHub answered #{response.code} for #{uri.path} with no usable Location" unless target
        raise ToolFailed, "GitHub redirected more than #{MAX_REDIRECTS} times for #{uri.path}" if redirects >= MAX_REDIRECTS

        log("GitHub moved #{uri.path} to #{target.split("?").first}")
        get(target, raw: raw, allow_missing: allow_missing, allow_empty: allow_empty, redirects: redirects + 1)
      when Net::HTTPNotFound
        return nil if allow_missing
        # GitHub answers 404 for a private repository that the token cannot read too, so the owner
        # is the one to ask.
        error = NotPublic.new("GitHub answered 404 for #{uri.path}: the repository is private or gone. #{GithubToken.advice}")
        error.http_status = 404
        raise error
      when Net::HTTPUnauthorized
        # GitHub answers 404, not 401, for a repository the token cannot read, so a 401 means
        # GITHUB_TOKEN itself is bad (expired or revoked), not the source.
        raise ToolFailed, "GitHub rejected GITHUB_TOKEN (401). Fix the token in the env file, then run the archive again."
      when Net::HTTPForbidden, Net::HTTPTooManyRequests
        raise Capturers.http_error(response.code, "GitHub answered #{response.code} for #{uri.path}: " \
                                                  "the API rate limit, or an abuse block. Run the archive again later.")
      else
        raise Capturers.http_error(response.code, "GitHub answered #{response.code} for #{uri.path}")
      end
    rescue *Download::NETWORK_ERRORS => e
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
