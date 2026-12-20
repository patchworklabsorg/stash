module Follows
  # What a source looks like now, as a short string that changes when the source changes, or nil
  # when Stash cannot tell. Follows::Check archives again only when it changes.
  #
  # Only GitHub repositories have one: the time of the last push to any branch, from the GitHub
  # API with pwlbot's token (Github::Api). A page, a video or a repository on another host has
  # none, so Follows::Check archives it on a fixed schedule.
  module Fingerprint
    def self.for(follow)
      owner, repo = follow.github_repo
      return nil unless owner

      github(owner, repo)
    end

    def self.github(owner, repo, accepted: false)
      response = ::Github::Api.request(:get, "/repos/#{owner}/#{repo}")
      case response.code.to_i
      when 200
        body = JSON.parse(response.body)
        pushed_at = body["pushed_at"]
        pushed_at.is_a?(String) ? "github:#{body["default_branch"]}:#{pushed_at}" : nil
      when 404
        # pwlbot may have an invitation that it has not accepted yet.
        return nil if accepted || !::Github::Invitations.accept(owner, repo)

        github(owner, repo, accepted: true)
      end
    rescue Capturers::Error, JSON::ParserError, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::OpenTimeout, Net::ReadTimeout => e
      Rails.logger.info("Follow: no fingerprint for #{owner}/#{repo}: #{e.class}")
      nil
    end
  end
end
