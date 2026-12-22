# Two archives of one URL next to each other: the screenshots and the difference of the visible
# texts (page.txt). Each side reads the archive's current page capture, when that is done.
class PageComparison
  Side = Data.define(:archive, :screenshot, :text)

  attr_reader :older, :newer

  def initialize(*archives)
    @older, @newer = archives.sort_by(&:created_at).map { |archive| side(archive) }
  end

  # The TextDiff, or nil when an archive has no page.txt or `diff` failed (#diff_failed?).
  def diff
    return @diff if defined?(@diff)

    @diff = texts? ? TextDiff.new(older.text.file.download, newer.text.file.download) : nil
  rescue Capturers::Error => e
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
    capture = archive.current_captures.find { |c| c.method_name == "page" && c.status == "done" }
    artifacts = capture&.artifacts.to_a
    Side.new(archive: archive, screenshot: artifacts.find { |a| a.role == "screenshot" },
      text: artifacts.find { |a| a.filename == "page.txt" })
  end
end
