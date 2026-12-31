# The filters of the archive list, for the page (ArchivesController) and the API
# (Api::V1::ArchivesController). docs/api.md lists them. They all apply together, and a blank
# value does not filter.
#
#   q                    the search term (Archive.matching)
#   kind                 one of Archive::KINDS
#   status               one of Archive::STATUSES
#   error_code           the code of Archive#problem, one of Capturers::CODES
#   failed_method        a capture method that failed, one of Capture::METHODS
#   host                 a host name, with or without "www."
#   app                  the client_id of a patch app
#   via                  what made the archive: "follow", "person" or "request" (a patch app's), as
#                        ApplicationHelper#archive_source names it
#   from, to             the creation time: a date (a whole day in `zone`, both ends included) or an
#                        ISO 8601 time
#   reference[project]   a value of the reference, matched in full
#   reference[patch]
#
# The page passes the zone of the reader (TimeHelper). The API keeps the default, UTC.
#
# A value that cannot match (an unknown status, a bad date) is an error, not a filter to ignore:
# the caller would read the whole archive as the answer. `apply` returns nothing then.
class ArchiveFilter
  KEYS = %w[q kind status error_code failed_method host app via from to].freeze
  REFERENCE_KEYS = %w[project patch].freeze
  CHOICES = {
    "kind" => Archive::KINDS,
    "status" => Archive::STATUSES,
    "error_code" => Capturers::CODES,
    "failed_method" => Capture::METHODS,
    "via" => %w[follow person request]
  }.freeze
  DATE = /\A\d{4}-\d{2}-\d{2}\z/
  # With an offset: Time.iso8601 reads a time without one in the zone of the server.
  TIME = /\A\d{4}-\d{2}-\d{2}T.*(Z|[+-]\d{2}:\d{2})\z/i

  # The names of the parameters that have a bad value.
  attr_reader :errors

  def initialize(params, zone: "UTC")
    @zone = zone
    @errors = []
    @values = KEYS.to_h { |key| [ key, read(key, params[key]) ] }
    reference = params[:reference]
    @reference = REFERENCE_KEYS.to_h { |key| [ key, nil ] }
    if reference.respond_to?(:key?)
      REFERENCE_KEYS.each { |key| @reference[key] = read("reference[#{key}]", reference[key]) }
      (reference.keys.map(&:to_s) - REFERENCE_KEYS).each { |key| @errors << "reference[#{key}]" }
    elsif reference.present?
      @errors << "reference"
    end
    CHOICES.each { |key, choices| @errors << key if self[key] && choices.exclude?(self[key]) }
    @from = parse_time("from") { |date| date.in_time_zone(@zone) }
    @to = parse_time("to") { |date| TimeHelper.end_of_date(date, @zone) }
  end

  # The value of a parameter as the caller gave it, or nil.
  def [](key)
    @values[key.to_s]
  end

  def reference(key)
    @reference[key.to_s]
  end

  def any?
    self[:q].present? || beyond_search?
  end

  # Whether anything other than the search term filters.
  def beyond_search?
    @values.except("q").values.any? || @reference.values.any? || errors.any?
  end

  def valid?
    errors.empty?
  end

  def apply(scope)
    return scope.none unless valid?

    scope = scope.matching(self[:q])
    scope = scope.where(@values.slice("kind", "status").compact)
    scope = scope.with_problem(self[:error_code]) if self[:error_code]
    scope = scope.with_failed_method(self[:failed_method]) if self[:failed_method]
    scope = scope.where(host: hosts) if self[:host]
    scope = scope.where(client_id: self[:app]) if self[:app]
    scope = made_by(scope)
    scope = scope.where(created_at: @from..@to) if @from || @to
    @reference.compact.each { |key, value| scope = scope.where("archives.reference ->> ? = ?", key, value) }
    # True for each match already. With it, Postgres can use index_archives_on_project.
    scope = scope.where(Archive::PROJECT_INDEXED) if reference(:project) && reference(:project).length <= Project::MAX_ID
    scope
  end

  private

  # A string without the null bytes that Postgres refuses, or nil when blank.
  def read(name, value)
    return nil if value.blank?
    return value.delete("\0").strip.presence if value.is_a?(String)

    @errors << name
    nil
  end

  def made_by(scope)
    case self[:via]
    when "follow" then scope.where.not(follow_id: nil)
    when "person" then scope.where(follow_id: nil).where.not(requested_by_sub: nil)
    when "request" then scope.where(follow_id: nil, requested_by_sub: nil)
    else scope
    end
  end

  def hosts
    host = self[:host].downcase.delete_prefix("www.")
    [ host, "www.#{host}" ]
  end

  def parse_time(key)
    value = self[key]
    return nil if value.nil?
    return yield(Date.iso8601(value)) if value.match?(DATE)
    raise ArgumentError unless value.match?(TIME)

    # Time.iso8601 moves February 31 to March. Date refuses it.
    Date.iso8601(value.first(10))
    Time.iso8601(value)
  rescue ArgumentError
    @errors << key
    nil
  end
end
