module Sources
  # Looks at the source of one URL (Sources::Look) and stores the answer on every archive of its
  # normalized URL. SourcesJob runs it for each source that is due.
  #
  #   - `gone` and `not_public` need two looks in a row with that answer, a week apart. The first
  #     one only sets source_pending_state.
  #   - `live` and `unknown` count at once.
  #   - A look with no answer changes no state, and it ends a row.
  #   - source_checked_at is the last time the source gave the answer in source_state.
  #   - The next look is a week later, or 30 days later when the state is older than SETTLED_AFTER.
  #
  # A capture that reads the source itself (git, a document, a video) and is done shows that the
  # source is live, so CaptureJob records that without a look.
  #
  # The updates skip updated_at: a look at the source is no change of the archive.
  class Check
    LOST_STATES = %w[gone not_public].freeze
    EVERY = 7.days
    SETTLED_EVERY = 30.days
    SETTLED_AFTER = 90.days

    # `archive` is the newest archive of the URL. Returns the answer of the look.
    def self.call(archive, now: Time.current)
      new(archive, now).call
    end

    # Records a capture that is done. A page capture proves nothing: a site can answer 200 with an error page.
    # An error here is logged only, because the capture and its files are stored.
    def self.captured(capture, now: Time.current)
      new(capture.archive, now).record("live") unless capture.method_name == "page"
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.error("Source of #{capture.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
    end

    # Puts the next look a week away and changes nothing else.
    def self.postpone(normalized_url, now: Time.current)
      Archive.where(normalized_url: normalized_url).update_all(source_next_check_at: now + EVERY)
    end

    def initialize(archive, now)
      @archive = archive
      @now = now
    end

    def call
      record(Look.call(@archive.url))
    end

    # Reads the archive again first: a look takes a while, and a capture can finish or an admin can
    # delete the archive in that time.
    def record(answer)
      @archive = Archive.find_by(id: @archive.id)
      return answer unless @archive

      @archive.assign_attributes(source_pending_state: nil, **changes(answer))
      @archive.source_next_check_at = @now + wait
      Archive.where(normalized_url: @archive.normalized_url).update_all(@archive.source_attributes)
      answer
    end

    private

    def changes(answer)
      if answer.nil?
        {}
      elsif answer == @archive.source_state
        { source_checked_at: @now, source_state_since: @archive.source_state_since || @now }
      elsif LOST_STATES.include?(answer) && @archive.source_pending_state != answer
        { source_pending_state: answer }
      else
        { source_state: answer, source_checked_at: @now, source_state_since: @now }
      end
    end

    def wait
      since = @archive.source_state_since
      return EVERY if since.nil? || @archive.source_pending_state

      since < @now - SETTLED_AFTER ? SETTLED_EVERY : EVERY
    end
  end
end
