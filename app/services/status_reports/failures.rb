module StatusReports
  # How many archives and captures failed, for the archives made in the last days. Each number has
  # the same archives as the archive list with the filters that the page links to (ArchiveFilter):
  # a window starts at the start of a day in UTC (`from`), and only the current captures count.
  module Failures
    WINDOWS = [ 7, 30 ].freeze

    def self.call(now: Time.current)
      { windows: WINDOWS.map { |days| window(days, now) } }
    end

    def self.window(days, now)
      from = (now.utc - days.days).to_date
      archives = Archive.where(created_at: from.in_time_zone("UTC")..)
      statuses = archives.group(:status).count
      captures = Capture.latest.where(archive_id: archives.select(:id), status: %w[done failed]).group(:method_name, :status).count
      {
        days: days, from: from.iso8601,
        # Also the ones that still run: a capture of theirs can have failed, and the list has them.
        archives: statuses.values.sum,
        failed: statuses["failed"].to_i, partial: statuses["partial"].to_i,
        methods: captures.keys.map(&:first).uniq.map { |name|
          failed = captures[[ name, "failed" ]].to_i
          { name: name, failed: failed, finished: failed + captures[[ name, "done" ]].to_i }
        },
        problems: Archive.problem_codes(archives).map { |code, count| { name: code, count: count } }
      }
    end
    private_class_method :window
  end
end
