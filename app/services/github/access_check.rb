require "net/http"

module Github
  # Can Stash read this GitHub repository? A patch app asks before it takes a repository URL,
  # so the team can invite pwlbot (Capturers::GithubToken::BOT) before the archive runs.
  #
  #   readable       GitHub shows the repository to Stash's token (or to anyone, without one)
  #   needs_access   GitHub answers 404: the repository is private and pwlbot cannot read it,
  #                  or it is gone. GitHub answers the same for both
  #   not_checked    not a GitHub repository URL, or GitHub did not give an answer (a rate limit,
  #                  an error, a bad token). The archive itself will tell
  #
  # One request to the REST API, through NetworkGuard (Capturers::Download.start). The token
  # goes to api.github.com only.
  class AccessCheck
    API = Capturers::Github::API
    Result = Data.define(:result, :hint)

    def call(url)
      owner, repo = Capturers::Router.github_repo(url)
      return not_checked("Stash checks GitHub repositories only.") unless owner

      case (status = repository_status(owner, repo))
      when 200, 301, 302, 307, 308 then Result.new(result: "readable", hint: nil)
      when 404 then Result.new(result: "needs_access", hint: needs_access_hint)
      when 401
        Rails.logger.warn("Github::AccessCheck: GitHub rejected GITHUB_TOKEN (401)")
        not_checked("Stash could not check the repository.")
      else
        Rails.logger.info("Github::AccessCheck: GitHub answered #{status}")
        not_checked("Stash could not check the repository.")
      end
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS => e
      Rails.logger.info("Github::AccessCheck: #{e.class}")
      not_checked("Stash could not check the repository.")
    end

    private

    def repository_status(owner, repo)
      uri = URI("#{API}/repos/#{owner}/#{repo}")
      request = Net::HTTP::Get.new(uri)
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = Capturers::Download::USER_AGENT
      request["Authorization"] = "Bearer #{Capturers::GithubToken.value}" if Capturers::GithubToken.value
      Capturers::Download.start(uri, deadline: 10.seconds.from_now) { |http| http.request(request) }.code.to_i
    end

    def needs_access_hint
      if Capturers::GithubToken.value
        "Stash cannot read this repository. Invite #{Capturers::GithubToken::BOT} to it with read access, " \
          "or make it public, then submit it again."
      else
        "Stash cannot read this repository. Make it public, then submit it again."
      end
    end

    def not_checked(hint)
      Result.new(result: "not_checked", hint: hint)
    end
  end
end
