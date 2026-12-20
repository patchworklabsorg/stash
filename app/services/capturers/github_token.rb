require "base64"

module Capturers
  # The GitHub token of the Stash bot account, pwlbot (GITHUB_TOKEN). With it, the github and git
  # captures read every repository that pwlbot can read, private ones too. Without it, they read
  # public repositories only.
  #
  # The token goes to github.com and api.github.com over https, and nowhere else: not to a
  # submodule or an LFS server on another host, and not on a redirect to another host. It never
  # goes on a command line, into a file or into the log.
  module GithubToken
    # The GitHub account that owns the token. A private repository is archived when its owner
    # invites this account with read access.
    BOT = "pwlbot".freeze
    GIT_URL = "https://github.com/".freeze

    def self.value
      ENV["GITHUB_TOKEN"].presence
    end

    # git config for the token, as environment variables (GIT_CONFIG_COUNT). git sends the
    # header only to URLs under https://github.com/, and curl drops it on a redirect to another
    # host. Empty without a token.
    def self.git_env
      return {} unless value

      {
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "http.#{GIT_URL}.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: #{basic}"
      }
    end

    # The headers for a request to `uri` outside git (the LFS batch API): the token for
    # https://github.com, nothing for any other place.
    def self.headers_for(uri)
      return {} unless value && uri.is_a?(URI::HTTPS) && uri.host == "github.com"

      { "Authorization" => basic }
    end

    # What to do about a repository on GitHub that Stash cannot read.
    def self.advice
      if value
        "Ask the owner to invite #{BOT} to the repository with read access, or to make it public, " \
          "then run the archive again."
      else
        "Ask the owner to make it public, then run the archive again."
      end
    end

    # GitHub takes a token as the password of HTTP basic auth, for any user name.
    def self.basic
      "Basic #{Base64.strict_encode64("x-access-token:#{value}")}"
    end
    private_class_method :basic
  end
end
