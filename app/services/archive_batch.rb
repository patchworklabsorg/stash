# Archives a list of URLs that a person pasted into the "Archive a URL" form. Each URL is checked
# alone, so a bad one does not stop the others. After #call every line is in one of three lists:
#
#   made     the new archives, in the order of the list
#   recent   the URLs that were archived less than RECENT ago, each with its newest archive. Nothing
#            new is made for these, unless the person asked for them again
#   refused  the archives that were not saved, with their errors, and the lines that repeat a URL
#
# The archives of a list of more than one URL share a `reference.batch` value, so the search finds
# them all, and their jobs run after the other jobs (ArchiveJob::BATCH_PRIORITY).
class ArchiveBatch
  LIMIT = 50
  RECENT = 24.hours
  # The most DNS lookups at the same time, so a list of slow hosts does not hold the request long.
  LOOKUPS = 10
  ID = /\Abatch-\d{8}-[a-z0-9]{8}\z/

  Recent = Data.define(:url, :archive)

  # The URLs of the form: a text with one on each line, or an array of URLs.
  def self.lines(value)
    Array.wrap(value).flat_map { |text| text.to_s.split(/\R/) }.map(&:strip).reject(&:empty?)
  end

  attr_reader :id, :made, :recent, :refused

  # `attributes` go on every archive. `id` is the batch that asks for its recent URLs again.
  def initialize(lines, attributes: {}, again: false, id: nil)
    @lines = lines
    @attributes = attributes
    @again = again
    @id = id.to_s.match?(ID) ? id : new_id
    @made = []
    @recent = []
    @refused = []
  end

  def call
    archives = @lines.map { |line| build(line) }
    check(archives)
    valid, @refused = archives.partition { |archive| archive.errors.empty? }
    latest = @again ? {} : latest_archives(valid)
    before, @made = valid.partition { |archive| latest.key?(archive.normalized_url) }
    @recent = before.map { |archive| Recent.new(url: archive.url, archive: latest[archive.normalized_url]) }
    # Checked above. Another validation would ask DNS again, one URL after the other.
    Archive.transaction { made.each { |archive| archive.save!(validate: false) } }
    made.each { |archive| ArchiveJob.set(priority: id && ArchiveJob::BATCH_PRIORITY).perform_later(archive) }
    self
  end

  private

  def new_id
    "batch-#{Time.current.utc.strftime("%Y%m%d")}-#{SecureRandom.alphanumeric(8).downcase}" if @lines.many?
  end

  def build(line)
    reference = @attributes.fetch(:reference, {}).merge({ "batch" => id }.compact)
    Archive.new(@attributes.merge(url: line, reference: reference))
  end

  # Validates each archive once. The threads only wait for DNS (Archive#url_is_public): a new
  # archive's validation does not use the database.
  def check(archives)
    unique = archives.uniq { |archive| UrlNormalizer.call(archive.url) }
    unique.each_slice(LOOKUPS) { |slice| slice.map { |archive| Thread.new { archive.valid? } }.each(&:join) }
    (archives - unique).each { |archive| archive.errors.add(:url, "is in the list more than once") }
  end

  def latest_archives(archives)
    Archive.where(normalized_url: archives.map(&:normalized_url), created_at: RECENT.ago..)
      .order(:created_at).index_by(&:normalized_url)
  end
end
