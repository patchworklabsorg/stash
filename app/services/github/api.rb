require "net/http"

module Github
  # One request to the GitHub REST API with Stash's token (Capturers::GithubToken), through
  # NetworkGuard (Capturers::Download.start). The host is always api.github.com. The whole call
  # ends after TIMEOUT seconds. Returns the Net::HTTPResponse, after Budget read its rate limit.
  module Api
    HOST = Capturers::Github::API
    TIMEOUT = 10
    METHODS = { get: Net::HTTP::Get, patch: Net::HTTP::Patch }.freeze

    def self.request(method, path)
      uri = URI("#{HOST}#{path}")
      request = METHODS.fetch(method).new(uri)
      request.body = "" if request.request_body_permitted?
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      request["User-Agent"] = Capturers::Download::USER_AGENT
      request["Authorization"] = "Bearer #{Capturers::GithubToken.value}" if Capturers::GithubToken.value
      # The deadline only bounds the read; DNS and connect have their own timeouts. Timeout
      # bounds the whole call, so a slow GitHub cannot hold a web thread.
      response = Timeout.timeout(TIMEOUT, Capturers::Timeout) do
        Capturers::Download.start(uri, deadline: TIMEOUT.seconds.from_now) { |http| http.request(request) }
      end
      Budget.record(response)
      response
    end
  end
end
