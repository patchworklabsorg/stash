# One method run against an archive's URL. Capturers::Router picks the methods; CaptureJob runs them.
#
# Statuses:
#   queued   waiting for a worker
#   running  the capturer is running
#   done     the capturer stored its artifacts
#   failed   the capturer raised, timed out or passed the size limit, or the page answered with an
#            HTTP error (it keeps the files of the error page); `error` says which, and
#            `error_code` is the reason in one word (Capturers::CODES: not_public, not_found,
#            blocked, too_large, timeout, tool_failed, unexpected)
#   skipped  the method does not apply after all (for example, HEAD said the URL is HTML, so no file)
#
# A capture is never deleted when it fails, so the archive shows what was tried. A rerun never
# deletes one either: it adds captures with the next `attempt` number, and the earlier ones keep
# their artifacts. The newest attempt of each method (Capture.latest) is what the archive reports.
class Capture < CentralRecord
  # The prefix "cap" is registered in internal-docs (encoded-id-prefixes.md).
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "cap"

  STATUSES = %w[queued running done failed skipped].freeze
  METHODS = Capturers::Router::METHODS

  belongs_to :archive, inverse_of: :captures
  has_many :artifacts, dependent: :destroy, inverse_of: :capture

  validates :method_name, inclusion: { in: METHODS }, uniqueness: { scope: %i[archive_id attempt] }
  validates :status, inclusion: { in: STATUSES }
  validates :attempt, numericality: { only_integer: true, greater_than: 0 }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :error_code, inclusion: { in: Capturers::CODES }, allow_nil: true

  # The newest attempt of each method in each archive.
  scope :latest, lambda {
    where(<<~SQL.squish)
      NOT EXISTS (
        SELECT 1 FROM captures newer
        WHERE newer.archive_id = captures.archive_id AND newer.method_name = captures.method_name
          AND newer.attempt > captures.attempt
      )
    SQL
  }
  scope :unfinished, -> { where(status: %w[queued running]) }

  def capturer
    Capturers::Router.capturer_for(method_name)
  end

  def finished?
    %w[done failed skipped].include?(status)
  end

  def duration
    return nil unless started_at && finished_at

    finished_at - started_at
  end

  # Appends a line to the log. The log is capped so a noisy tool cannot fill the table. A tool
  # prints bytes, and Postgres refuses invalid UTF-8 and NUL, so those become U+FFFD. An HTTP
  # header value is tagged as binary, so the line is read as UTF-8 first.
  def log!(line)
    text = line.to_s.dup.force_encoding(Encoding::UTF_8).scrub.tr("\0", "\uFFFD")
    self.log = "#{log}#{text.chomp}\n".last(64.kilobytes)
  end
end
