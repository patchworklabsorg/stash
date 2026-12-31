module Github
  # Can Stash read this GitHub repository? A patch app asks before it takes a repository URL,
  # so the team can invite pwlbot (Capturers::GithubToken::BOT) before the archive runs.
  #
  #   readable       GitHub shows the repository to Stash's token (or to anyone, without one)
  #   needs_access   GitHub answers 404: the repository is private and pwlbot cannot read it,
  #                  or it does not exist. GitHub answers the same for both
  #   not_checked    not a GitHub repository URL, or GitHub did not give an answer (a rate limit,
  #                  an error, a bad token). The archive itself will tell
  #
  # On a 404 with a token, it first accepts a pending invitation of pwlbot to the repository
  # (Invitations), then asks again. A readable answer is cached for CACHE_FOR and a needs_access
  # answer for NEEDS_ACCESS_CACHE_FOR, so a patch app cannot spend pwlbot's API quota on one
  # repository.
  class AccessCheck
    Result = Data.define(:result, :hint)
    NAME = /\A(?!\.{1,2}\z)[A-Za-z0-9_.-]+\z/
    CACHE_FOR = 10.minutes
    NEEDS_ACCESS_CACHE_FOR = 30.seconds
    NOT_CHECKED_HINT = "Stash could not check the repository.".freeze

    def call(url)
      owner, repo = Capturers::Router.github_repo(url)
      return not_checked("Stash checks GitHub repositories only.") unless owner.to_s.match?(NAME) && repo.to_s.match?(NAME)

      key = "github/access/#{owner.downcase}/#{repo.downcase}"
      case Rails.cache.read(key)
      when "readable" then return readable
      when "needs_access" then return Result.new(result: "needs_access", hint: needs_access_hint)
      end

      status = repository_status(owner, repo)
      status = repository_status(owner, repo) if status == 404 && Invitations.accept(owner, repo)

      case status
      when 200, 301, 302, 307, 308
        Rails.cache.write(key, "readable", expires_in: CACHE_FOR)
        readable
      when 404
        # Short, so a person who just invited pwlbot waits at most this long.
        Rails.cache.write(key, "needs_access", expires_in: NEEDS_ACCESS_CACHE_FOR)
        Result.new(result: "needs_access", hint: needs_access_hint)
      when 401
        Rails.logger.warn("Github::AccessCheck: GitHub rejected GITHUB_TOKEN (401)")
        not_checked(NOT_CHECKED_HINT)
      else
        Rails.logger.info("Github::AccessCheck: GitHub answered #{status}")
        not_checked(NOT_CHECKED_HINT)
      end
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS => e
      Rails.logger.info("Github::AccessCheck: #{e.class}")
      not_checked(NOT_CHECKED_HINT)
    end

    # Whether github.com answers 404 to a visitor for a repository that Stash can read: a private one,
    # or one with an invitation of pwlbot. True too when GitHub gives no clear answer, because a 404
    # then proves nothing. False for a wrong path in a public repository.
    def hidden_from_visitors?(url)
      owner, repo = Capturers::Router.github_repo(url)
      return false unless Capturers::GithubToken.value && owner.to_s.match?(NAME) && repo.to_s.match?(NAME)

      response = Api.request(:get, "/repos/#{owner}/#{repo}")
      return Invitations.accept(owner, repo) if response.code.to_i == 404

      response.code.to_i != 200 || JSON.parse(response.body)["private"] != false
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS, JSON::ParserError => e
      Rails.logger.info("Github::AccessCheck: #{e.class}")
      true
    end

    private

    # A redirect means a renamed or moved repository that the token can see.
    def repository_status(owner, repo)
      Api.request(:get, "/repos/#{owner}/#{repo}").code.to_i
    end

    def readable
      Result.new(result: "readable", hint: nil)
    end

    def needs_access_hint
      if Capturers::GithubToken.value
        "Stash cannot read this repository: it is private, or it does not exist. If it is private, invite " \
          "#{Capturers::GithubToken::BOT} to it with read access, or make it public, then submit it again."
      else
        "Stash cannot read this repository: it is private, or it does not exist. If it is private, make it " \
          "public, then submit it again."
      end
    end

    def not_checked(hint)
      Result.new(result: "not_checked", hint: hint)
    end
  end
end
