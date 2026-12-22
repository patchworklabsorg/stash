module StatusReports
  # Does GITHUB_TOKEN still work, and how much of the API rate limit is left? One call to GitHub's
  # /rate_limit answers both, and GitHub does not count it. A token that works is asked about once
  # a day. After any other answer, the next run asks again.
  #
  # The report never holds the token or a part of it, and neither does the log.
  #
  #   works      GitHub took the token
  #   rejected   GitHub answered 401: the token expired or was revoked
  #   no_answer  another status, or none
  #   not_set    there is no token, so GitHub is not asked
  module GithubCheck
    ASK_AGAIN_AFTER = 23.hours

    def self.call(now: Time.current)
      return { result: "not_set" } unless Capturers::GithubToken.value

      last = StatusReport.find_by(name: "github")
      return nil if last && last.data["result"] == "works" && last.reported_at > now - ASK_AGAIN_AFTER

      ask
    end

    def self.ask
      response = Github::Api.request(:get, "/rate_limit")
      case response.code.to_i
      when 200
        core = JSON.parse(response.body).fetch("resources").fetch("core")
        { result: "works", limit: core.fetch("limit"), remaining: core.fetch("remaining"),
          expires_at: response["github-authentication-token-expiration"] }
      when 401 then { result: "rejected" }
      else { result: "no_answer", detail: "GitHub answered #{response.code.to_i}" }
      end
    rescue StandardError => e
      # The class only: nothing of the request goes into the report.
      { result: "no_answer", detail: e.class.name }
    end
    private_class_method :ask
  end
end
