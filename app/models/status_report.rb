# The last answer of one check on the admin status page (/admin). StatusReportsJob writes the rows
# in the worker, and the page only reads them, so a page load never counts the whole archive. The
# worker is also the process that has the capture tools.
#
# One row for each name, replaced each time. The services in app/services/status_reports/ make the
# data. It is jsonb, so the keys are strings when the page reads it.
# A change that renames or removes a key needs a migration that deletes the rows: the page cannot
# read the old shape, and the job makes the new one within an hour.
class StatusReport < CentralRecord
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "rpt"

  NAMES = %w[storage failures follows github tools].freeze
  # The job runs every hour, so a report this old means that no worker runs it. The GitHub check
  # runs once a day.
  STALE_AFTER = Hash.new(3.hours).merge("github" => 27.hours).freeze

  validates :name, inclusion: { in: NAMES }, uniqueness: true
  validates :reported_at, presence: true

  def self.store!(name, data, now: Time.current)
    find_or_initialize_by(name: name).update!(data: data, reported_at: now)
  end

  def stale?(now = Time.current)
    reported_at <= now - STALE_AFTER[name]
  end
end
