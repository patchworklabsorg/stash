module Github
  # GitHub allows a number of API requests an hour for the token (5000), and captures, access
  # checks and follows share them. A look of a follow can wait, so when less than RESERVE of the
  # hour's requests is left, the looks stop until GitHub's limit resets.
  #
  # Github::Api records every answer here. Follows::Fingerprint calls check! before a look. The
  # pause is kept in the process's cache; the headers count for every process that uses the token.
  module Budget
    # The part of the hour's requests that is kept for captures and access checks.
    RESERVE = 0.2
    MIN_PAUSE = 1.minute
    MAX_PAUSE = 1.hour
    KEY = "github/budget/paused_until".freeze

    # The looks wait until `resume_at`.
    class Low < StandardError
      attr_reader :resume_at

      def initialize(resume_at)
        @resume_at = resume_at
        super("few GitHub API requests are left, wait until #{resume_at.iso8601}")
      end
    end

    # GitHub names the wait in Retry-After, or in X-RateLimit-Reset when no request is left. A 429
    # with neither, or a 403 that names a rate limit, means at least one minute. The limit in a 401
    # is not the token's limit.
    def self.record(response)
      return if response.code.to_i == 401

      wait = pause_after(response)
      return unless wait

      resume_at = Time.current + wait.clamp(MIN_PAUSE, MAX_PAUSE)
      Rails.cache.write(KEY, resume_at, expires_at: resume_at)
      Rails.logger.info("Github::Budget: follows wait until #{resume_at.iso8601}")
    end

    def self.check!
      resume_at = Rails.cache.read(KEY)
      raise Low, resume_at if resume_at&.future?
    end

    def self.pause_after(response)
      return response["retry-after"].to_i.seconds if response["retry-after"].to_i.positive?

      limit, remaining, reset = %w[limit remaining reset].map { |name| Integer(response["x-ratelimit-#{name}"], exception: false) }
      return Time.zone.at(reset) - Time.current if limit && remaining && reset && remaining < limit * RESERVE

      MIN_PAUSE if response.code.to_i == 429 || (response.code.to_i == 403 && response.body.to_s.match?(/rate limit/i))
    end
    private_class_method :pause_after
  end
end
