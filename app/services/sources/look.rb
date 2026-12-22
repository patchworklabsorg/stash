module Sources
  # One look at the original of an archive. Returns what the source says about itself, or nil when
  # it gave no answer that says anything (a timeout, a 5xx, a 403 or 429 for the archiver, a
  # private address). Sources::Check decides what one answer changes.
  #
  #   live         the source is there
  #   gone         404, 410 or 451, or the host name does not exist
  #   not_public   the source needs a sign-in, or it is gone: git hosts and Google Docs answer the
  #                same for both
  #   unknown      the host answers 200 for a deleted post or video too, so a 200 says nothing
  #
  # A GitHub repository is asked through Github::AccessCheck, a repository on another host with
  # `git ls-remote` (Capturers::GitRemote), and everything else with a HEAD request. When there is
  # no repository, the URL can still be another page of the host (gitlab.com/-/snippets/1), so it
  # gets the HEAD request too. Each one goes through NetworkGuard.
  module Look
    # The most time for the HTTP requests of one look, redirects included.
    HTTP_TIMEOUT = 30
    # Kinds with hosts that answer 200 when the video or the post was deleted (YouTube, X).
    SOFT_404_KINDS = %w[video gallery].freeze
    GOOGLE_SIGN_IN = "accounts.google.com".freeze
    # Hosts that answer 404, or their sign-in page, for a private page and for one that is gone.
    PRIVATE_HOSTS = (%w[github.com gist.github.com raw.githubusercontent.com docs.google.com] + Capturers::Router::GIT_HOSTS).freeze
    SIGN_IN_PATH = %r{/(sign_?in|log_?in)\b}i
    # git's output when the host refused the client. It says nothing about the repository.
    GIT_REFUSED = /error: 403/

    module_function

    def call(url)
      return of_github(url) if Capturers::Router.github_repo(url)

      NetworkGuard.addresses_for!(URI.parse(url).host)
      Capturers::Router.kind_for(url) == "repo" ? of_git(url) : of_http(url)
    rescue Socket::ResolutionError => e
      e.error_code == Socket::EAI_NONAME ? "gone" : nil
    rescue NetworkGuard::PrivateAddress, Capturers::Error, *Capturers::Download::NETWORK_ERRORS => e
      Rails.logger.info("Sources::Look: no answer from #{URI.parse(url).host}: #{e.class}")
      nil
    end

    def of_github(url)
      case ::Github::AccessCheck.new.call(url).result
      when "readable" then "live"
      when "needs_access" then of_http(url) || "not_public"
      # GitHub blocked the repository (451), or gave no answer.
      else "gone" if of_http(url) == "gone"
      end
    end

    def of_git(url)
      Capturers::EgressProxy.open do
        remote = Capturers::GitRemote.new(url)
        remote.ls_remote("--quiet", remote.clone_url, "HEAD")
      end
      "live"
    rescue Capturers::ToolFailed => e
      output = e.tool_output.to_s.scrub
      raise if output.match?(GIT_REFUSED) || !output.match?(Capturers::GitRemote::NO_REPOSITORY)

      of_http(url) || "not_public"
    end

    def of_http(url)
      response, uri = ::Timeout.timeout(HTTP_TIMEOUT, Capturers::Timeout) do
        Capturers::Download.head(url, confirm_errors: true)
      end
      hides_private = hides_private?(url) || hides_private?(uri.to_s)
      redirected = uri != URI.parse(url)
      return "not_public" if redirected && (uri.host == GOOGLE_SIGN_IN || (hides_private && uri.path.match?(SIGN_IN_PATH)))

      case response.code.to_i
      when 200..299 then soft_404?(url) || soft_404?(uri.to_s) ? "unknown" : "live"
      when 401 then "not_public"
      when 404 then hides_private ? "not_public" : "gone"
      when 410, 451 then "gone"
      end
    end

    def hides_private?(url)
      PRIVATE_HOSTS.include?(Capturers::Router.bare_host(URI.parse(url))) || Capturers::Router.kind_for(url) == "repo"
    end

    def soft_404?(url)
      SOFT_404_KINDS.include?(Capturers::Router.kind_for(url))
    end
  end
end
