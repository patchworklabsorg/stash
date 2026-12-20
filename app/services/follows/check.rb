module Follows
  # One look at a followed source. FollowsJob runs it for each follow that is due.
  #
  #   1. A follow past its end time stops (ended). A follow with FOLLOW_MAX_ARCHIVES archives
  #      stops (archive_limit), so a busy repository cannot fill the bucket.
  #   2. While the last archive still runs, nothing new starts.
  #   3. A source with a fingerprint (Follows::Fingerprint) is archived when the fingerprint
  #      changed, or when the last archive failed. A source without one is archived when the
  #      last archive is FOLLOW_UNCHECKED_HOURS old.
  #   4. The next look is FOLLOW_CHECK_HOURS later.
  #
  # Returns the new Archive, or nil.
  class Check
    def self.call(follow, now: Time.current)
      new(follow, now).call
    end

    def initialize(follow, now)
      @follow = follow
      @now = now
    end

    def call
      return stop("ended") if follow.ends_at <= now
      return stop("archive_limit") if follow.archives_count >= Follow.max_archives

      archive = nil
      last = follow.last_archive
      unless last && !last.finished?
        fingerprint = Fingerprint.for(follow)
        archive = start_archive(fingerprint) if changed?(fingerprint, last)
      end
      follow.update!(last_checked_at: now, next_check_at: now + Follow.check_every)
      archive
    end

    private

    attr_reader :follow, :now

    def changed?(fingerprint, last)
      return true if last.nil?
      return last.created_at <= now - Follow.unchecked_every if fingerprint.nil?

      fingerprint != follow.fingerprint || last.status == "failed"
    end

    def start_archive(fingerprint)
      archive = Archive.create!(url: follow.url, client_id: client_id, requested_by_sub: follow.requested_by_sub,
        # Without "submission": a patch app's idempotency key would make this archive the same
        # as the one the submission made.
        reference: follow.reference.except("submission"), follow: follow,
        note: "Follow #{follow.public_id}")
      follow.update!(last_archive: archive, fingerprint: fingerprint, archives_count: follow.archives_count + 1)
      ArchiveJob.perform_later(archive)
      archive
    end

    def client_id
      follow.owner == Follow::STASH_OWNER ? nil : follow.owner
    end

    def stop(reason)
      follow.stop!(reason, now: now)
      nil
    end
  end
end
