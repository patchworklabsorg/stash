module Follows
  # What a source looks like now, as a short string that changes when the source changes, or nil
  # when Stash cannot tell. Follows::Check archives again only when it changes.
  #
  # A git repository has one, on every host. What it is depends on the follow's `watch`.
  #
  # "default": the commit at the head of the default branch, as "git:<commit>". That
  # is the commit the git capture keeps (archives.revision), so a push to another branch
  # (gh-pages, a bot's branch) is no change. For GitHub the commit comes from the GitHub API with
  # pwlbot's token (Github::Api), for any other host from `git ls-remote` through an egress proxy
  # (Capturers::GitRemote).
  #
  # "all": a digest of every branch and tag with its commit, as "refs:<digest>", from one
  # `git ls-remote` for every host. Capturers::Refs says which refs stay out.
  #
  # A page, a video, a repository whose host gives no answer, or one with too many refs to read
  # in one answer has none, so Follows::Check archives it on a fixed schedule.
  #
  # Raises Github::Budget::Low when few GitHub API requests are left: that look must wait, and it
  # is not a host without an answer.
  module Fingerprint
    PREFIX = "git:".freeze
    REFS_PREFIX = "refs:".freeze

    def self.for(follow)
      if follow.watch_all?
        of_refs(remote(follow) { |git| refs(git, follow) }) if Capturers::Router.kind_for(follow.url) == "repo"
      elsif (owner_repo = follow.github_repo)
        of_revision(github_head(*owner_repo))
      elsif Capturers::Router.kind_for(follow.url) == "repo"
        of_revision(remote(follow, &:head_commit))
      end
    end

    # The fingerprint of a commit, to compare with an archive's revision.
    def self.of_revision(revision)
      revision.present? ? "#{PREFIX}#{revision}" : nil
    end

    def self.of_refs(refs)
      refs.nil? || refs.empty? ? nil : "#{REFS_PREFIX}#{refs.digest}"
    end

    # What the block reads from the repository with `git ls-remote`, or nil without an answer.
    # FollowsJob runs outside a capture, so the proxy that refuses private addresses is opened
    # here.
    def self.remote(follow)
      Capturers::EgressProxy.open { yield Capturers::GitRemote.new(follow.url) }
    rescue Capturers::Error, SystemCallError, IOError => e
      Rails.logger.info("Follow: no fingerprint for #{follow.public_id}: #{e.class}")
      nil
    end

    # GitHub says "Repository not found" for a private repository that pwlbot was invited to but
    # has not accepted yet, so it accepts and asks once more, the same as #github_head.
    def self.refs(git, follow, accepted: false)
      git.refs
    rescue Capturers::ToolFailed => e
      raise if accepted || !follow.github_repo || !e.tool_output.to_s.scrub.match?(/Repository not found/i) ||
        !::Github::Invitations.accept(*follow.github_repo)

      refs(git, follow, accepted: true)
    end

    # One API request: the list of commits starts at the head of the default branch, unless the
    # request names another branch. An empty repository answers 409.
    def self.github_head(owner, repo, accepted: false)
      ::Github::Budget.check!
      response = ::Github::Api.request(:get, "/repos/#{owner}/#{repo}/commits?per_page=1")
      case response.code.to_i
      when 200
        sha = JSON.parse(response.body).dig(0, "sha")
        sha.is_a?(String) && sha.match?(/\A\h{40,64}\z/) ? sha : nil
      when 404
        # pwlbot may have an invitation that it has not accepted yet.
        return nil if accepted || !::Github::Invitations.accept(owner, repo)

        github_head(owner, repo, accepted: true)
      when 403, 429
        # A rate limit raises here. Any other refusal is a repository that gives no answer.
        ::Github::Budget.check!
        nil
      end
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS, JSON::ParserError, TypeError => e
      Rails.logger.info("Follow: no fingerprint for #{owner}/#{repo}: #{e.class}")
      nil
    end
  end
end
