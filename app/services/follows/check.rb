module Follows
  # One look at a followed source. FollowsJob runs it for each follow that is due.
  #
  #   1. A follow past its end time stops (ended). A follow with FOLLOW_MAX_ARCHIVES archives
  #      stops (archive_limit), so a busy repository cannot fill the bucket.
  #   2. While the last archive still runs, nothing new starts. An archive that has not finished
  #      after STUCK_AFTER (a lost job, every capture skipped) counts as failed.
  #   3. A source with a fingerprint (Follows::Fingerprint) is archived when the fingerprint
  #      changed. A source without one is archived when the last archive is
  #      FOLLOW_UNCHECKED_HOURS old.
  #   4. A failed last archive is tried again at most once per FOLLOW_UNCHECKED_HOURS, and after
  #      MAX_RETRIES failures in a row once a week (FAILING_EVERY) or when the source changes, so
  #      a source that always fails does not take the capture workers.
  #   5. The next look is FOLLOW_CHECK_HOURS later.
  #
  # `fingerprint` can come from the caller (FollowsJob reads it before it locks the follow), or
  # Check reads it. Returns the new Archive, or nil.
  class Check
    MAX_RETRIES = 3
    # How often a source that failed MAX_RETRIES times in a row is tried again, when it shows no
    # change. A page that was down for a few days still gets archived once it is back.
    FAILING_EVERY = 7.days
    NOT_READ = Object.new.freeze

    def self.call(follow, now: Time.current, fingerprint: NOT_READ)
      new(follow, now, fingerprint).call
    end

    # How long an archive can run before a follow stops waiting for it.
    def self.stuck_after
      (3 * Capturers.timeout) + 1.hour
    end

    def initialize(follow, now, fingerprint)
      @follow = follow
      @now = now
      @fingerprint = fingerprint
    end

    def call
      return stop("ended") if follow.ends_at <= now
      return stop("archive_limit") if follow.archives_count >= Follow.max_archives

      archive = nil
      last = last_archive
      unless running?(last)
        fingerprint = @fingerprint.equal?(NOT_READ) ? Fingerprint.for(follow) : @fingerprint
        archive = start_archive(fingerprint) if archive?(fingerprint, last)
      end
      follow.update!(last_checked_at: now, next_check_at: now + Follow.check_every)
      archive
    end

    private

    attr_reader :follow, :now

    # The follow's last archive. When an admin deleted it, the newest one left.
    def last_archive
      follow.last_archive || follow.archives.reorder(created_at: :desc).first
    end

    # An archive changes (updated_at) as its captures finish, and a rerun resets it, so a long
    # quiet spell means a lost job.
    def running?(last)
      last && !last.finished? && last.updated_at > now - self.class.stuck_after
    end

    # A partial archive whose git capture failed counts as failed too: it does not hold the commit
    # that the follow saw, and the fingerprint shows no change until the next push. A source with
    # no fingerprint stays on the daily schedule for its page.
    def failed?(archive, fingerprint)
      archive.status == "failed" || !archive.finished? ||
        fingerprint.present? && archive.current_captures.any? { |capture| capture.method_name == "git" && capture.status == "failed" }
    end

    def archive?(fingerprint, last)
      return true if last.nil?

      changed = fingerprint && fingerprint != known_fingerprint(last)
      return true if changed
      return retry?(last, fingerprint) if failed?(last, fingerprint)

      fingerprint.nil? && last.created_at <= now - Follow.unchecked_every
    end

    # What the source looked like at the last archive: the commit it holds, or what the follow saw.
    # The commit does not say where the other branches and the tags were, so with watch "all" only
    # the follow knows, and nothing does once an admin deleted that archive.
    def known_fingerprint(last)
      return (follow.fingerprint if follow.last_archive) if follow.watch_all?

      Fingerprint.of_revision(last.revision) || follow.fingerprint
    end

    def retry?(last, fingerprint)
      recent = follow.archives.reorder(created_at: :desc).limit(MAX_RETRIES).to_a
      failing = recent.size >= MAX_RETRIES && recent.all? { |archive| failed?(archive, fingerprint) }
      last.updated_at <= now - (failing ? FAILING_EVERY : Follow.unchecked_every)
    end

    def start_archive(fingerprint)
      archive = Archive.create!(url: follow.url, client_id: client_id, requested_by_sub: follow.requested_by_sub,
        # Without "submission": a patch app's idempotency key would make this archive the same
        # as the one the submission made.
        reference: follow.reference.except("submission"), follow: follow,
        note: "Follow #{follow.public_id}")
      # A host that gave no answer once must not make the same refs look new at the next look.
      fingerprint ||= follow.fingerprint if follow.watch_all?
      follow.update!(last_archive: archive, fingerprint: fingerprint, archives_count: follow.archives_count + 1)
      ArchiveJob.perform_later(archive)
      Events.follow_archived(follow, archive)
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
