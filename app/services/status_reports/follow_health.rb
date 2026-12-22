module StatusReports
  # The active follows, and those of them that a person has to look at: the ones near
  # FOLLOW_MAX_ARCHIVES, where a follow stops for good, and the ones whose last archives all failed
  # (Follows::Check then tries only once a week).
  module FollowHealth
    NEAR_LIMIT = 0.9
    LISTED = 20

    def self.call
      near = Follow.active.where(archives_count: (Follow.max_archives * NEAR_LIMIT).ceil..)
      failing = Follow.active.find_each.select { |follow| failing?(follow) }
      {
        active: Follow.active.count, limit: Follow.max_archives,
        near_limit: near.count, near_limit_list: list(near.order(archives_count: :desc).limit(LISTED)),
        failing: failing.size, failing_list: list(failing.first(LISTED))
      }
    end

    # An archive that still runs says nothing yet, so only finished ones count.
    def self.failing?(follow)
      finished = follow.archives.where.not(completed_at: nil).reorder(created_at: :desc).limit(Follows::Check::MAX_RETRIES)
      Follows::Check.failing?(finished.to_a, follow.fingerprint)
    end

    def self.list(follows)
      follows.map { |follow| { id: follow.public_id, url: follow.url, owner: follow.owner, archives: follow.archives_count } }
    end
    private_class_method :failing?, :list
  end
end
