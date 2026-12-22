module Follows
  # What a source looks like now, as a short string that changes when the source changes, or nil
  # when Stash cannot tell. Follows::Check archives again only when it changes.
  #
  # A git repository has one, on every host: the commit at the head of its default branch. That
  # is the commit the git capture keeps (archives.revision), so a push to another branch
  # (gh-pages, a bot's branch) is no change. For GitHub the commit comes from the GitHub API with
  # pwlbot's token (Github::Api), for any other host from `git ls-remote` through an egress proxy
  # (Capturers::GitRemote). A page, a video or a repository whose host gives no answer has none,
  # so Follows::Check archives it on a fixed schedule.
  module Fingerprint
    PREFIX = "git:".freeze

    def self.for(follow)
      if (owner_repo = follow.github_repo)
        of_revision(github_head(*owner_repo))
      elsif Capturers::Router.kind_for(follow.url) == "repo"
        of_revision(remote_head(follow))
      end
    end

    # The fingerprint of a commit, to compare with an archive's revision.
    def self.of_revision(revision)
      revision.present? ? "#{PREFIX}#{revision}" : nil
    end

    # The head commit of a repository outside GitHub. FollowsJob runs outside a capture, so the
    # proxy that refuses private addresses is opened here.
    def self.remote_head(follow)
      Capturers::EgressProxy.open { Capturers::GitRemote.new(follow.url).head_commit }
    rescue Capturers::Error, SystemCallError, IOError => e
      Rails.logger.info("Follow: no fingerprint for #{follow.public_id}: #{e.class}")
      nil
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
