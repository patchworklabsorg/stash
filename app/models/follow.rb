# A follow: Stash archives one URL again and again while the follow is active, so a reviewer
# can see how a project grew. Each copy is a normal Archive that points back here. The follow
# only decides when the next archive is made (Follows::Check) and when to stop.
#
# Krater starts a follow when a project is approved and stops it when the project ends. A client
# that does not drive gives an end time, or gets DEFAULT_DAYS, and Stash stops the follow at that
# time by itself. Every follow has an end time, so none runs forever.
#
# States, derived (see #state):
#   active   the follow checks the source on its schedule
#   stopped  the owner stopped it, or Stash did (stop_reason says why)
#   ended    its end time passed
class Follow < CentralRecord
  # A short public id, for example fol_4k8xJm2pN9qW. The prefix "fol" is registered in
  # internal-docs (encoded-id-prefixes.md).
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "fol"

  # The owner of a follow that an archivist started on a Stash page.
  STASH_OWNER = "stash".freeze
  STOP_REASONS = %w[requested ended archive_limit].freeze

  # What makes a new archive of a git repository. It changes nothing for any other source.
  #   default  a new head commit on the default branch
  #   all      any branch or tag that is added, moved or removed (Capturers::Refs)
  WATCHES = %w[default all].freeze

  # The values of a follow that has no change to archive (Follows::Check).
  NO_CHANGE = { pending_fingerprint: nil, pending_at: nil, first_change_at: nil }.freeze

  has_many :archives, -> { order(:created_at) }, dependent: :nullify, inverse_of: :follow
  belongs_to :last_archive, class_name: "Archive", optional: true

  validates :url, presence: true, length: { maximum: 2048 }
  validates :normalized_url, :host, :owner, :ends_at, :next_check_at, presence: true
  validates :stop_reason, inclusion: { in: STOP_REASONS }, allow_nil: true
  validates :watch, inclusion: { in: WATCHES }
  validate :url_is_http
  validate :ends_at_in_range, if: -> { check_ends_at || will_save_change_to_ends_at? }
  validate :url_is_public, if: :will_save_change_to_url?

  before_validation :normalize

  scope :active, -> { where(stopped_at: nil) }
  # Active, and not past its end time. A follow past it stays active until its next look stops it.
  scope :watching, -> { active.where(ends_at: Time.current..) }
  scope :due, ->(now = Time.current) { active.where(next_check_at: ..now) }
  scope :for_url, ->(url) { where(normalized_url: UrlNormalizer.call(url)) }

  # Settings, read from the environment each time so tests can change them.
  #
  # FOLLOW_LOOK_MINUTES     how often Stash looks at a followed source (15)
  # FOLLOW_QUIET_MINUTES    how long the source must stay the same after a change before Stash
  #                         archives it (30)
  # FOLLOW_MAX_WAIT_HOURS   the longest wait after the first change that a look saw, and the
  #                         shortest time between two archives of changes (6)
  # FOLLOW_UNCHECKED_HOURS  how often Stash archives a source it cannot check for a change (24)
  # FOLLOW_COPY_DAYS        how old the last archive of a page gets before Stash keeps a copy with
  #                         the same text (7). 0 keeps a copy at each look
  # FOLLOW_DEFAULT_DAYS     how long a follow lasts when the client gives no end time (90)
  # FOLLOW_MAX_DAYS         the latest end time a client can ask for, from now (365)
  # FOLLOW_MAX_ARCHIVES     the most archives one follow makes; then it stops (100)
  def self.look_every = ENV.fetch("FOLLOW_LOOK_MINUTES", 15).to_f.minutes
  def self.quiet_for = ENV.fetch("FOLLOW_QUIET_MINUTES", 30).to_f.minutes
  def self.max_wait = ENV.fetch("FOLLOW_MAX_WAIT_HOURS", 6).to_f.hours
  def self.unchecked_every = ENV.fetch("FOLLOW_UNCHECKED_HOURS", 24).to_f.hours
  def self.copy_every = ENV.fetch("FOLLOW_COPY_DAYS", 7).to_f.days
  def self.default_length = ENV.fetch("FOLLOW_DEFAULT_DAYS", 90).to_i.days
  def self.max_length = ENV.fetch("FOLLOW_MAX_DAYS", 365).to_i.days
  def self.max_archives = ENV.fetch("FOLLOW_MAX_ARCHIVES", 100).to_i

  # From this many archives on, a follow makes no weekly copy, so the rest is left for changes, and
  # the status page lists it. At max_archives it stops for good.
  def self.near_limit = (max_archives * 0.9).ceil

  # When a follow ends that a person asked for by day: the end of that day in the
  # person's time zone, at most FOLLOW_MAX_DAYS from now. Nil when the value is not a day.
  def self.ends_at_for(day, zone)
    [ TimeHelper.end_of_date(Date.iso8601(day.to_s), zone), max_length.from_now - 1.minute ].min
  rescue ArgumentError # Date::Error, or a string that is too long
    nil
  end

  # The project a reference names, as the key of the unique index. A follow per owner, URL and
  # project: two projects that link the same repository get a follow each.
  def self.reference_key_from(reference)
    value = reference.is_a?(Hash) ? reference["project"] : nil
    value.is_a?(String) || value.is_a?(Integer) ? value.to_s.first(200) : ""
  end

  # Starts a follow, or renews the one the owner already has for the URL and project. A renewal
  # moves the end time and starts a stopped or ended follow again, except one that stopped at
  # FOLLOW_MAX_ARCHIVES: that stays stopped. A renewal without `watch` keeps the one it has.
  # Returns [follow, created?]. Raises ActiveRecord::RecordInvalid for a bad URL, end time or
  # `watch`.
  def self.start!(url:, owner:, reference: {}, ends_at: nil, watch: nil, requested_by_sub: nil, now: Time.current)
    reference = reference.is_a?(Hash) ? reference : {}
    ends_at ||= now + default_length
    # A caller can start a follow inside its own transaction: the savepoint keeps that one usable
    # for the retry below.
    transaction(requires_new: true) do
      follow = find_or_initialize_by(owner: owner, normalized_url: UrlNormalizer.call(url),
        reference_key: reference_key_from(reference))
      created = follow.new_record?
      # A renewal works on the locked row, so a FollowsJob that stops the follow at the same time
      # cannot leave it stopped behind an answer that says active.
      follow.lock! unless created
      follow.watch = watch unless watch.nil?
      renew(follow, created: created, url: url, reference: reference, ends_at: ends_at,
        requested_by_sub: requested_by_sub, now: now)
      [ follow, created ]
    end
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def self.renew(follow, created:, url:, reference:, ends_at:, requested_by_sub:, now:)
    follow.assign_attributes(url: url, reference: reference, ends_at: ends_at, requested_by_sub: requested_by_sub || follow.requested_by_sub)
    restarted = follow.stopped_at && follow.stop_reason != "archive_limit"
    # The looks of the run before, or at another `watch`, say nothing about this one
    # (#answers?, #refs_unreadable?).
    if restarted || (follow.active? && follow.will_save_change_to_watch?)
      follow.assign_attributes(last_checked_at: nil, fingerprint_read_at: nil)
    end
    if created || restarted
      follow.stopped_at = nil
      follow.stop_reason = nil
      follow.assign_attributes(NO_CHANGE)
      # The first look comes one interval after the start, not now: the patch app archived the
      # URL when it took it. That look archives the source once, because the follow has no
      # archive of its own to compare with yet.
      follow.next_check_at = now + look_every
    end
    follow.check_ends_at = true
    follow.save!
  ensure
    follow.check_ends_at = false
  end
  private_class_method :renew

  # Set by start! so that the end time is checked even when it did not change.
  attr_accessor :check_ends_at

  # On the locked row, so two stops at the same time make one change and one event.
  def stop!(reason, now: Time.current)
    with_lock do
      next if stopped_at

      update!(stopped_at: now, stop_reason: reason)
      Events.follow_stopped(self)
    end
  end

  # The follow's last archive. When an admin deleted it, the newest one left.
  def newest_archive
    last_archive || archives.reorder(created_at: :desc).first
  end

  def state
    if stopped_at.nil? then "active"
    elsif stop_reason == "ended" then "ended"
    else "stopped"
    end
  end

  def active?
    stopped_at.nil?
  end

  def watch_all?
    watch == "all"
  end

  # True when the source gave a fingerprint not long ago, so a look without one is a short failure
  # of the host.
  def answers?(now = Time.current)
    fingerprint_read_at.present? && fingerprint_read_at > now - self.class.unchecked_every
  end

  # True when the follow should watch every ref of a repository and cannot: the host gives no
  # answer, or the repository has no commits or is past the limits of Capturers::Refs. Check then
  # archives it once per FOLLOW_UNCHECKED_HOURS, and the timeline says so. False before the first
  # look.
  def refs_unreadable?
    active? && watch_all? && last_checked_at.present? && !answers? && Capturers::Router.kind_for(url) == "repo"
  end

  # A GitHub repository: owner and repo, or nil. Its change check reads the GitHub API,
  # the check of a repository on any other host runs `git ls-remote` (Follows::Fingerprint).
  def github_repo
    Capturers::Router.kind_for(url) == "repo" ? Capturers::Router.github_repo(url) : nil
  end

  private

  def normalize
    self.url = url.to_s.strip
    self.normalized_url = UrlNormalizer.call(url) if url.present?
    self.host = UrlNormalizer.host(url) if url.present?
    self.reference = {} unless reference.is_a?(Hash)
    self.reference_key = self.class.reference_key_from(reference)
  end

  def ends_at_in_range
    return if ends_at.nil?

    now = Time.current
    errors.add(:ends_at, "must be in the future") if ends_at <= now
    errors.add(:ends_at, "must be within #{self.class.max_length.inspect} from now") if ends_at > now + self.class.max_length
  end

  def url_is_public
    errors.add(:url, "points to a private or internal address") if errors[:url].empty? && NetworkGuard.private_host?(url)
  end

  def url_is_http
    uri = URI.parse(url.to_s)
    errors.add(:url, "must be an http or https URL") unless uri.is_a?(URI::HTTP) && uri.host.present?
  rescue URI::Error
    errors.add(:url, "is not a valid URL")
  end
end
