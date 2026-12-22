module Follows
  # Starts the follows that a person asked for on the "Archive a URL" form: one for each repository
  # of the list, until `ends_at`. They belong to Stash and have no project, as the ones from the
  # timeline page. A follow that cannot start does not stop the others, and the archives stay.
  #
  #   follows   the active follows
  #   problems  the reason for each URL that has none, by URL
  class Watch
    # What to say about a follow that stopped at the archive limit (Follow.start!).
    def self.limit_reached
      "Stash's follow of this URL made #{Follow.max_archives} archives, the most one follow can make, so it stays stopped."
    end

    attr_reader :follows, :problems

    def initialize(urls, ends_at:, requested_by_sub:)
      @urls = urls
      @ends_at = ends_at
      @requested_by_sub = requested_by_sub
      @follows = []
      @problems = {}
    end

    def call
      @urls.each do |url|
        follow = longer(url) || start(url)
        follow.active? ? follows << follow : problems[url] = self.class.limit_reached
      rescue ActiveRecord::RecordInvalid => e
        problems[url] = "Could not follow: #{e.record.errors.full_messages.to_sentence}."
      end
      self
    end

    private

    # An active follow never gets an earlier end: the form did not show the end it has.
    def longer(url)
      Follow.watching.for_url(url).find_by(owner: Follow::STASH_OWNER, reference_key: "", ends_at: @ends_at..)
    end

    def start(url)
      Follow.start!(url: url, owner: Follow::STASH_OWNER, ends_at: @ends_at, requested_by_sub: @requested_by_sub).first
    end
  end
end
