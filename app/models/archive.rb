# One request to archive one URL. The unit that a patch app references and that a reviewer opens.
#
# Statuses:
#   queued   ArchiveJob has not run yet, or no capture has started
#   running  at least one capture is running, and none has finished
#   done     every capture that applies is done
#   partial  at least one capture is done and at least one failed
#   failed   no capture is done
#
# The status is derived from the current captures (see #refresh_status!). Only a rerun sets it by
# hand, to queued (see #start_rerun!).
#
# Every archive finishes. When every capture is skipped, a page capture runs in their place
# (#capture_page_instead!). When a job is lost, StuckArchivesJob ends the archive (#stuck?).
#
# Stash stores the requester's Weave sub only, never a name or email (member data rule).
class Archive < CentralRecord
  # A short public id, for example arc_4k8xJm2pN9qW. The prefix "arc" is registered in
  # internal-docs (encoded-id-prefixes.md).
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "arc"

  STATUSES = %w[queued running done partial failed].freeze
  # `history`: what became of `previous_revision`, the commit of the newest earlier
  # archive whose git capture was done before this one started (Capturers::Git). Nil when there
  # was nothing to compare, or git gave no answer.
  #   continues  the earlier commit is in the history of `revision`
  #   rewritten  it is not: a force-push or a new repository replaced it, or the default branch is
  #              now a branch without it
  HISTORIES = %w[continues rewritten].freeze
  # `follow_reason`: why the look at a followed page made this archive (FollowPageJob). Nil for any
  # other archive, also for one of a follow that had no text to compare.
  #   text_changed  the visible text is not the one of the archive before it
  #   weekly_copy   the text is the same, and that archive is Follow.copy_every old
  FOLLOW_REASONS = %w[text_changed weekly_copy].freeze
  KINDS = Capturers::Router::KINDS
  # Whether the original is still at the URL (Sources::Look, Sources::Check). The archives of one
  # normalized URL share the values. One that is made during a look can differ until the next look.
  SOURCE_STATES = %w[live gone not_public unknown].freeze
  SOURCE_COLUMNS = %w[source_state source_checked_at source_state_since source_pending_state source_next_check_at].freeze

  # The longest note, in characters.
  MAX_NOTE = 2000

  # The rows of index_archives_on_project. A query for a project needs this condition to use it.
  PROJECT_INDEXED = "char_length(archives.reference ->> 'project') <= 200".freeze

  # Every capture of every attempt. `current_captures` has the newest attempt of each method: the
  # status, the problem, the API and the archive page read those.
  has_many :captures, -> { order(:position) }, dependent: :destroy, inverse_of: :archive
  has_many :current_captures, -> { latest.order(:position, :method_name) }, class_name: "Capture", inverse_of: :archive
  has_many :artifacts, through: :captures
  # The follow that made this archive, when one did (Follow).
  belongs_to :follow, optional: true

  validates :url, presence: true, length: { maximum: 2048 }
  validates :normalized_url, :host, presence: true
  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :history, inclusion: { in: HISTORIES }, allow_nil: true
  validates :follow_reason, inclusion: { in: FOLLOW_REASONS }, allow_nil: true
  validates :source_state, inclusion: { in: SOURCE_STATES }
  validates :note, length: { maximum: MAX_NOTE }
  validate :url_is_http
  # A DNS lookup, so only when the URL changes.
  validate :url_is_public, if: :will_save_change_to_url?

  before_validation :normalize
  before_create :start_source_checks
  # The time belongs to the comparison with this archive (FollowPageJob).
  before_destroy { Follow.where(last_archive_id: id).update_all(last_unchanged_at: nil) }

  scope :recent, -> { order(created_at: :desc) }
  scope :unfinished, -> { where(status: %w[queued running]) }
  scope :stuck, ->(now = Time.current) { unfinished.where(updated_at: ..now - stuck_after) }
  scope :for_url, ->(url) { where(normalized_url: UrlNormalizer.call(url)) }
  # The archives that hold a repository, with the list of its refs (Capturers::Git).
  scope :with_repository, -> { where(id: Capture.where(method_name: "git", status: "done").select(:archive_id)) }
  # The exact test for "a reference value has the term". jsonb_each_text is a set-returning
  # function, so no index answers it; REFERENCE_NARROWS_TO narrows the rows first.
  REFERENCE_HAS_TERM = <<~SQL.squish.freeze
    EXISTS (
      SELECT 1 FROM jsonb_each_text(
        CASE WHEN jsonb_typeof(archives.reference) = 'object' THEN archives.reference ELSE '{}'::jsonb END
      ) AS ref(key, value)
      WHERE ref.value ILIKE :p
    )
  SQL
  # The whole JSON text of the reference, which has its own trigram index. It narrows the rows
  # before the exact test, which still decides: a row it lets through can still be rejected (a
  # piece that sits across two values, or in a key), and it drops no row the exact test would keep.
  REFERENCE_NARROWS_TO = "archives.reference::text ILIKE :piece".freeze
  # jsonb writes these escaped in its text form ("a\"b" for a"b, "a\\\\b" for a\\b), so the JSON
  # text does not hold them as they were typed.
  ESCAPED_IN_JSON_TEXT = /["\\\u0000-\u001F]/
  # Below three characters there is no whole trigram to look up, so an index does not help. It does
  # not help a term without letters and digits ("---") either: pg_trgm makes trigrams of words only.
  MIN_TRIGRAM = 3

  # Archives whose URL, host, note or any reference value (project, member, submission ...) has the term.
  # Reference keys are not searched. A blank term matches all.
  #
  # Each field has a trigram index (pg_trgm), so Postgres answers the ILIKE from an index instead
  # of reading every row. For a term with many matches it walks created_at and stops at the first
  # page, which is faster; the planner chooses. A count of all the matches cannot stop early, so the
  # total of a broad term still reads most of the table.
  scope :matching, lambda { |term|
    term = term.to_s.strip.first(200)
    next all if term.empty?

    piece = reference_piece(term)
    reference = piece ? "#{REFERENCE_NARROWS_TO} AND #{REFERENCE_HAS_TERM}" : REFERENCE_HAS_TERM
    binds = { p: "%#{sanitize_sql_like(term)}%" }
    binds[:piece] = "%#{sanitize_sql_like(piece)}%" if piece
    where("archives.url ILIKE :p OR archives.host ILIKE :p OR archives.note ILIKE :p OR (#{reference})", **binds)
  }

  # The longest piece of the term that jsonb writes as it is: the term without its escaped
  # characters. A reference value that holds the term holds this piece too, and so does the JSON
  # text of the reference, so REFERENCE_NARROWS_TO with this piece drops no matching row. nil when
  # no piece is long enough for a trigram, and the exact test then runs alone: such a term reads
  # every row, so a search of one or two characters that matches nothing stays slow.
  #
  # This holds for a libc collation, which the central database uses. Under an ICU collation a
  # character next to an escape can lowercase differently inside the JSON text than in the piece
  # (a Greek sigma at the end of a word), and the narrowing would then drop a matching row.
  def self.reference_piece(term)
    piece = term.split(ESCAPED_IN_JSON_TEXT).max_by(&:length).to_s
    piece.length >= MIN_TRIGRAM ? piece : nil
  end

  # Archives whose #problem has the code. The same choice as #problem, in SQL: of the current
  # captures, the first failed one in the order of Capturers::CODES. A failure without a code is
  # "tool_failed".
  scope :with_problem, lambda { |code|
    where(id: Capture.from(problems, :problems).where("problems.code = ?", code).select("problems.archive_id"))
  }
  # Archives whose current capture with the method failed.
  scope :with_failed_method, ->(name) { where(id: Capture.latest.where(method_name: name, status: "failed").select(:archive_id)) }

  # One row for each archive with a problem: its archive_id and the code. See with_problem.
  def self.problems
    rank = sanitize_sql([ "array_position(ARRAY[?], captures.error_code::text)", Capturers::CODES ])
    Capture.latest.where(status: "failed")
      .select("DISTINCT ON (captures.archive_id) captures.archive_id, COALESCE(captures.error_code, 'tool_failed') AS code")
      .order(Arel.sql("captures.archive_id, #{rank}, captures.position"))
  end

  # How many of these archives have each code, as { code => count }.
  def self.problem_codes(archives)
    Capture.from(problems.where(archive_id: archives.select(:id)), :problems).group("problems.code").count("*")
  end

  # The normalized URLs whose source is due for a look, oldest first, at most `per_host` for one host.
  def self.sources_due(now = Time.current, per_host:, limit:)
    due_at = "MIN(COALESCE(source_next_check_at, '-infinity'))"
    urls = where(source_next_check_at: [ nil, ..now ]).group(:normalized_url, :host)
      .select(:normalized_url, "#{due_at} AS due_at", "ROW_NUMBER() OVER (PARTITION BY host ORDER BY #{due_at}, normalized_url) AS place")
    unscoped.from(urls, :urls).where("place <= ?", per_host).order("due_at", "normalized_url").limit(limit).pluck("normalized_url")
  end

  # The submission a patch app references, when it gives one. With a client_id, it makes POST
  # /api/v1/archives idempotent (see Api::V1::ArchivesController).
  def self.submission_ref_from(reference)
    value = reference.is_a?(Hash) ? reference["submission"] : nil
    value.is_a?(String) && value.present? ? value.first(200) : nil
  end

  # How long an unfinished archive can go without a change before its job counts as lost.
  def self.stuck_after
    [ 3 * Capturers.timeout, Capturers.hugging_face_timeout ].max + 1.hour
  end

  # Sets the status from the current captures. Call it after a capture changes. On the locked row: when the
  # last two captures end at the same time, only one of them sees the archive finish, so the patch
  # app gets one event.
  def refresh_status!
    with_lock do
      was_finished = finished?
      self.status = status_from_captures
      self.completed_at = finished? ? Time.current : nil
      # Also when the status stays the same: a capture that finished is progress (#stuck?).
      self.updated_at = Time.current
      save!
      tell_patch_app if finished? && !was_finished
    end
  rescue ActiveRecord::RecordNotFound
    nil # An admin deleted the archive while a capture ran.
  end

  # An archive changes (updated_at) each time a capture finishes, so a long quiet spell can mean a
  # lost job. It can also mean a long queue: StuckArchivesJob looks at the jobs to tell.
  def stuck?(now = Time.current)
    !finished? && updated_at <= now - self.class.stuck_after
  end

  # When every current capture was skipped (a URL that ends in .pdf and serves HTML), a page capture
  # of what the URL serves is still evidence. Returns the new capture, or nil when none is needed.
  # It runs with the `priority` of the skipped capture's job.
  def capture_page_instead!(priority: nil)
    with_lock do
      current = current_captures.to_a
      page = current.find { |capture| capture.method_name == "page" }
      # A page capture that a rerun dropped (ArchiveJob) never started. It can run after all.
      next if current.empty? || current.any? { |capture| capture.status != "skipped" } || page&.started_at

      attempt = current.map(&:attempt).max
      attempt += 1 if page
      # GoodJob is in the same database, so the row and its job are saved together.
      captures.create!(method_name: "page", attempt: attempt, position: current.map(&:position).max + 1)
        .tap { |capture| CaptureJob.set(priority: priority).perform_later(capture) }
    end
  rescue ActiveRecord::RecordNotFound
    nil # An admin deleted the archive while a capture ran.
  end

  # Ends the archive: each current capture that has not finished fails with the reason. An archive
  # with no captures gets a failed page capture, because #problem and the API read the reason from
  # one. A rerun that has no captures of its own yet leaves the status of the earlier ones.
  def fail_unfinished!(error)
    with_lock do
      next if finished?

      captures.create!(method_name: "page") if captures.none?
      current_captures.unfinished.each do |capture|
        capture.update!(status: "failed", error: error, error_code: "unexpected", finished_at: Time.current)
      end
      refresh_status!
    end
  end

  # Puts a finished archive back to queued and returns the arguments for the ArchiveJob of its next
  # attempt, or nil when the archive is not finished. Deletes nothing: the captures so far, their
  # artifacts and the revision stay. With `failed_only`, the next attempt has the failed methods only.
  def start_rerun!(failed_only: false)
    with_lock do
      next unless finished?

      methods = failed_only ? current_captures.where(status: "failed").pluck(:method_name) : nil
      attempt = captures.maximum(:attempt).to_i + 1
      update!(status: "queued", completed_at: nil)
      { attempt: attempt, methods: methods }.compact
    end
  end

  def finished?
    %w[done partial failed].include?(status)
  end

  # The refs.txt of these archives, by archive id. The newest one when an archive has more.
  def self.refs_files(ids)
    Artifact.joins(:capture).where(filename: "refs.txt", captures: { method_name: "git", status: "done", archive_id: ids })
      .order("captures.finished_at").select("artifacts.*, captures.archive_id").index_by(&:archive_id)
  end

  # What stopped the archive, when something did: the failed capture whose error code matters
  # most to the person who submitted the URL (Capturers::CODES order), as a hash with the code,
  # the method, the message and a hint for a person. Nil while nothing has failed.
  def problem
    failed = current_captures.select { |c| c.status == "failed" }
    return nil if failed.empty?

    capture = failed.min_by { |c| [ Capturers::CODES.index(c.error_code) || Capturers::CODES.size, c.position ] }
    code = capture.error_code || "tool_failed"
    { code: code, method: capture.method_name, message: capture.error, hint: Capturers.hint(code) }
  end

  # The archives of the same URL made before this one that hold a repository, newest first.
  def earlier_repositories(finished_by: Time.current)
    self.class.where(normalized_url: normalized_url, created_at: ...created_at).where.not(revision: nil)
      .where(id: Capture.where(method_name: "git", status: "done", finished_at: ..finished_by).select(:archive_id)).recent
  end

  # True when the original cannot be read any more: it is gone, or it is gone or private.
  def original_lost?
    Sources::Check::LOST_STATES.include?(source_state)
  end

  # The other archives of the URL that hold a file.
  def other_copies
    self.class.where(normalized_url: normalized_url).where.not(id: id).where(id: Capture.joins(:artifacts).select(:archive_id))
  end

  def source_attributes
    attributes.slice(*SOURCE_COLUMNS)
  end

  # The page.txt of an archive that is a page and nothing else, or nil. Follows::Check compares it.
  def page_text
    captures = current_captures.to_a
    return unless status == "done" && captures.map(&:method_name) == [ "page" ]

    captures.first.artifacts.find { |artifact| artifact.filename == PageText::FILENAME }
  end

  def history_rewritten?
    history == "rewritten"
  end

  # The archive that still holds the commit that a rewrite removed, or nil.
  def previous_revision_holder
    earlier_repositories.find_by(revision: previous_revision) if previous_revision
  end

  def title
    "#{host} · #{kind}"
  end

  private

  # Once for each run that finishes. The git capture sets `history`, so it is complete when the
  # archive is. A rerun of other captures leaves `history` as it was, and that is no new rewrite.
  def tell_patch_app
    Events.archive_finished(self)
    Events.follow_history_rewritten(self) if follow && history_rewritten? && git_done_in_last_run?
  end

  def git_done_in_last_run?
    captures.exists?(attempt: captures.maximum(:attempt), method_name: "git", status: "done")
  end

  def status_from_captures
    all = current_captures.pluck(:status)
    states = all - %w[skipped]
    if all.empty? then "queued"
    elsif states.empty? || states.all?("failed") then "failed"
    elsif states.all?("queued") then "queued"
    elsif states.all?("done") then "done"
    elsif states.any?("running") || states.any?("queued") then "running"
    elsif states.any?("done") then "partial"
    else "failed"
    end
  end

  def normalize
    self.url = url.to_s.strip
    self.normalized_url = UrlNormalizer.call(url) if url.present?
    self.host = UrlNormalizer.host(url) if url.present?
    self.kind ||= Capturers::Router.kind_for(url) if url.present?
    self.submission_ref = self.class.submission_ref_from(reference)
    self.reference = {} unless reference.is_a?(Hash)
  end

  # An archive of a URL that Stash has already gets what the last look said. Its captures read the
  # source now, so its first look is a week away.
  def start_source_checks
    earlier = self.class.where(normalized_url: normalized_url).recent.first
    assign_attributes(earlier.source_attributes) if earlier
    self.source_next_check_at = Time.current + Sources::Check::EVERY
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
