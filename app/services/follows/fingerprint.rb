module Follows
  # What a source looks like now, as a short string that changes when the source changes, or nil
  # when Stash cannot tell. Follows::Check archives again only when it changes.
  #
  # Only GitHub repositories have one: the commit at the head of the default branch, from the
  # GitHub API with pwlbot's token (Github::Api). That is the commit the git capture keeps
  # (archives.revision), so a push to another branch (gh-pages, a bot's branch) is no change. A
  # page, a video or a repository on another host has none, so Follows::Check archives it on a
  # fixed schedule.
  module Fingerprint
    PREFIX = "github:".freeze

    def self.for(follow)
      owner, repo = follow.github_repo
      return nil unless owner

      sha = github_head(owner, repo)
      sha ? "#{PREFIX}#{sha}" : nil
    end

    # The fingerprint of a commit, to compare with an archive's revision.
    def self.of_revision(revision)
      revision.present? ? "#{PREFIX}#{revision}" : nil
    end

    def self.github_head(owner, repo, accepted: false)
      response = ::Github::Api.request(:get, "/repos/#{owner}/#{repo}")
      case response.code.to_i
      when 200
        branch = JSON.parse(response.body)["default_branch"]
        return nil unless branch.is_a?(String) && branch.present?

        branch_response = ::Github::Api.request(:get, "/repos/#{owner}/#{repo}/branches/#{ERB::Util.url_encode(branch)}")
        return nil unless branch_response.code.to_i == 200

        sha = JSON.parse(branch_response.body).dig("commit", "sha")
        sha.is_a?(String) && sha.match?(/\A\h{40,64}\z/) ? sha : nil
      when 404
        # pwlbot may have an invitation that it has not accepted yet.
        return nil if accepted || !::Github::Invitations.accept(owner, repo)

        github_head(owner, repo, accepted: true)
      end
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS, JSON::ParserError, TypeError => e
      Rails.logger.info("Follow: no fingerprint for #{owner}/#{repo}: #{e.class}")
      nil
    end
  end
end
