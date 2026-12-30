module Follows
  # One look at a followed source. FollowsJob runs it for each follow that is due.
  #
  #   1. A follow past its end time stops (ended), after one last archive when a change that a
  #      look saw is not archived yet. A follow with FOLLOW_MAX_ARCHIVES archives
  #      stops (archive_limit), so a busy repository cannot fill the bucket.
  #   2. While the last archive still runs, nothing new starts. An archive that has not finished
  #      after Archive.stuck_after (a lost job) counts as failed.
  #   3. A source with a fingerprint (Follows::Fingerprint) is archived when the fingerprint
  #      changed and then stayed the same for FOLLOW_QUIET_MINUTES, or FOLLOW_MAX_WAIT_HOURS
  #      after the first change, so a burst of pushes makes one archive. Two such archives are at
  #      least #min_gap apart.
  #      A source that gave no fingerprint for FOLLOW_UNCHECKED_HOURS is archived when the last
  #      archive is that old. One look without an answer changes nothing.
  #      For a page that has a text to compare, that daily archive becomes a look: FollowPageJob
  #      captures the page, and keeps the files as a new archive only when the text changed.
  #   4. A failed last archive is tried again at most once per FOLLOW_UNCHECKED_HOURS, and after
  #      MAX_RETRIES failures in a row once a week (FAILING_EVERY) or when the source changes, so
  #      a source that always fails does not take the capture workers.
  #   5. The next look is FOLLOW_LOOK_MINUTES later, or NO_ANSWER_EVERY later for a source that
  #      gives no fingerprint.
  #
  # `fingerprint` can come from the caller (FollowsJob reads it before it locks the follow), or
  # Check reads it. Returns the new Archive, or nil.
  class Check
    MAX_RETRIES = 3
    # How often a source that failed MAX_RETRIES times in a row is tried again, when it shows no
    # change. A page that was down for a few days still gets archived once it is back.
    FAILING_EVERY = 7.days
    # How often Stash looks at a source that gives no fingerprint. Its archives are a day apart, and
    # a git host that does not answer holds a look for up to 30 seconds.
    NO_ANSWER_EVERY = 1.hour
    NOT_READ = Object.new.freeze

    def self.call(follow, now: Time.current, fingerprint: NOT_READ)
      new(follow, now, fingerprint).call
    end

    # Whether these archives, the newest ones of a follow, are `count` failures.
    def self.failing?(archives, fingerprint, count = MAX_RETRIES)
      archives.size >= count && archives.all? { |archive| failed?(archive, fingerprint) }
    end

    # A partial archive whose git capture failed counts as failed too: it does not hold the commit
    # that the follow saw, and the fingerprint shows no change until the next push. So does one
    # without the large files of a Hugging Face repository, unless the next try would fail the same
    # way. A source with no fingerprint stays on the daily schedule for its page.
    def self.failed?(archive, fingerprint)
      archive.status == "failed" || !archive.finished? ||
        fingerprint.present? && archive.current_captures.any? { |capture| capture.status == "failed" && holds_repository?(capture) }
    end

    def self.holds_repository?(capture)
      capture.method_name == "git" ||
        capture.method_name == "huggingface" && %w[too_large not_public].exclude?(capture.error_code)
    end
    private_class_method :holds_repository?

    def initialize(follow, now, fingerprint)
      @follow = follow
      @now = now
      @fingerprint = fingerprint
    end

    def call
      return finish if follow.ends_at <= now
      return stop("archive_limit") if follow.archives_count >= Follow.max_archives

      archive = nil
      last = follow.newest_archive
      fingerprint = @fingerprint
      unless running?(last)
        fingerprint = Fingerprint.for(follow) if fingerprint.equal?(NOT_READ)
        follow.fingerprint_read_at = now if fingerprint
        archive = start(fingerprint, last) if archive?(fingerprint, last)
      end
      follow.update!(last_checked_at: now, next_check_at: now + (fingerprint ? Follow.look_every : [ NO_ANSWER_EVERY, Follow.look_every ].max))
      archive
    end

    # Makes the follow's next archive. With `enqueue: false` the caller makes the captures
    # (FollowPageJob has the files already).
    def start_archive(fingerprint, enqueue: true)
      archive = Archive.create!(url: follow.url, client_id: client_id, requested_by_sub: follow.requested_by_sub,
        # Without "submission": a patch app's idempotency key would make this archive the same
        # as the one the submission made.
        reference: follow.reference.except("submission"), follow: follow,
        note: "Follow #{follow.public_id}")
      # A host that gave no answer once must not make the same refs look new at the next look.
      fingerprint ||= follow.fingerprint if follow.watch_all?
      forget_change
      follow.update!(last_archive: archive, fingerprint: fingerprint, archives_count: follow.archives_count + 1, last_unchanged_at: nil)
      ArchiveJob.perform_later(archive) if enqueue
      Events.follow_archived(follow, archive)
      archive
    end

    private

    attr_reader :follow, :now

    # The new archive, or nil for a page: FollowPageJob makes one if the text changed.
    def start(fingerprint, last)
      return start_archive(fingerprint) unless last&.page_text

      follow.page_looked_at = now
      FollowPageJob.perform_later(follow, last)
      nil
    end

    def running?(last)
      last && !last.finished? && !last.stuck?(now)
    end

    def archive?(fingerprint, last)
      return true if last.nil?

      changed = fingerprint && fingerprint != known_fingerprint(last)
      return settled?(fingerprint, last) if changed

      forget_change if fingerprint
      return retry?(last, fingerprint) if self.class.failed?(last, fingerprint)

      !answers? && [ last.created_at, follow.page_looked_at ].compact.max <= now - Follow.unchecked_every
    end

    # True when the source gave a fingerprint not long ago, so a look without one is a short
    # failure of the host.
    def answers?
      follow.fingerprint_read_at.present? && follow.fingerprint_read_at > now - Follow.unchecked_every
    end

    # Keeps the change on the follow, and says if it is time to archive it.
    def settled?(fingerprint, last)
      if follow.pending_fingerprint != fingerprint
        follow.assign_attributes(pending_fingerprint: fingerprint, pending_at: now)
        follow.first_change_at ||= now
      end
      return false if last.created_at > now - min_gap(last, fingerprint)

      follow.pending_at <= now - Follow.quiet_for || follow.first_change_at <= now - Follow.max_wait
    end

    # The shortest time between two archives of changes. Once half of FOLLOW_MAX_ARCHIVES is
    # used, the rest is spread over the time that is left, so a busy repository does not reach
    # the limit long before the follow ends. After one failed archive the next one does not wait
    # for the spread; after two it does, so a source that always fails does not use up the rest.
    def min_gap(last, fingerprint)
      left = Follow.max_archives - follow.archives_count
      return Follow.max_wait if left > Follow.max_archives / 2
      return Follow.max_wait if self.class.failed?(last, fingerprint) && !failing?(2, fingerprint)

      [ Follow.max_wait, (follow.ends_at - last.created_at) / left ].max
    end

    def forget_change
      follow.assign_attributes(Follow::NO_CHANGE)
    end

    # The end time passed. A pending change waited for quiet, for #min_gap or for the API budget,
    # and it gets its archive now. The follow stops too when its URL cannot be archived any more
    # (the host has a private address now).
    def finish
      pending = follow.pending_fingerprint
      archive = start_archive(pending) if pending && follow.archives_count < Follow.max_archives
      stop("ended")
      archive
    rescue ActiveRecord::RecordInvalid
      stop("ended")
    end

    # What the source looked like at the last archive: the commit it holds, or what the follow saw.
    # The commit does not say where the other branches and the tags were, so with watch "all" only
    # the follow knows, and nothing does once an admin deleted that archive.
    def known_fingerprint(last)
      return (follow.fingerprint if follow.last_archive) if follow.watch_all?

      Fingerprint.of_revision(last.revision) || follow.fingerprint
    end

    def retry?(last, fingerprint)
      last.updated_at <= now - (failing?(MAX_RETRIES, fingerprint) ? FAILING_EVERY : Follow.unchecked_every)
    end

    # True when the last `count` archives all failed.
    def failing?(count, fingerprint)
      recent = follow.archives.reorder(created_at: :desc).limit(count).to_a
      self.class.failing?(recent, fingerprint, count)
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
