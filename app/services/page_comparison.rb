# Two archives of one URL next to each other: the screenshots and the difference of the visible
# texts (page.txt). Each side shows the newest page capture that is done, of any attempt: a rerun
# that failed does not hide the files that are stored. The sides are in the order of those
# captures, not of the archives, because a rerun gives an old archive a new copy.
class PageComparison
  Side = Data.define(:archive, :time, :screenshot, :text)

  # When the page copy of each archive was made, by archive id. The archives with no copy are not in
  # it. The captures stay out of memory: their logs can be large.
  def self.times(archives)
    Capture.where(archive_id: archives.map(&:id), method_name: "page", status: "done").order(:attempt)
      .pluck(:archive_id, Arel.sql("COALESCE(captures.finished_at, captures.created_at)")).to_h
  end

  attr_reader :older, :newer

  def initialize(*archives)
    @older, @newer = archives.map { |archive| side(archive) }.sort_by(&:time)
  end

  # The TextDiff, or nil when an archive has no page.txt or the texts could not be compared
  # (#diff_failed?).
  def diff
    return @diff if defined?(@diff)

    @diff = texts? ? TextDiff.new(older.text.file.download, newer.text.file.download) : nil
  rescue Capturers::Error, ActiveStorage::FileNotFoundError => e
    Rails.logger.warn("Compare #{older.archive.public_id} and #{newer.archive.public_id}: #{e.class}: #{e.message}")
    @diff_failed = true
    @diff = nil
  end

  def diff_failed?
    diff
    @diff_failed == true
  end

  def without_text
    [ older, newer ].reject(&:text)
  end

  private

  def texts?
    without_text.empty?
  end

  def side(archive)
    capture = archive.captures.where(method_name: "page", status: "done").reorder(attempt: :desc).first
    artifacts = capture&.artifacts.to_a
    Side.new(archive: archive, time: capture&.finished_at || capture&.created_at || archive.created_at,
      screenshot: artifacts.find { |a| a.role == "screenshot" }, text: artifacts.find { |a| a.filename == PageText::FILENAME })
  end
end
