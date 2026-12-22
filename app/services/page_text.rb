# The visible text of an archived page (page.txt, Capturers::Page), made safe to store and ready to
# compare. The text comes from the page, so it can hold anything: it is data, and a view escapes it.
module PageText
  # A sentence of a line: it ends at a full stop with a space after it, so "$3.50" and
  # "example.org" stay whole. A piece with no end is cut at 1,000 characters.
  SENTENCE = /\S.{0,999}?(?:(?<=[.!?])(?=\s)|(?<=。)|\z)|\S.{0,999}/
  # The last line of a page.txt that was cut at the limit.
  CUT_MARK = "[Stash cut the text here]".freeze

  # Valid UTF-8 with no control characters but the tab and the line feed, or "" for a value that
  # is not a string (the page's own scripts can change what the browser answers). Active Storage
  # gives a file as binary: page.txt is always UTF-8.
  def self.clean(text)
    return "" unless text.is_a?(String)

    text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
    text.encode("UTF-8", invalid: :replace, undef: :replace).scrub.gsub(/\r\n?/, "\n")
      .gsub(/[\u0000-\u0008\u000B-\u001F\u007F]/, "").strip
  end

  # True for a page.txt that does not hold all of the text of its page.
  def self.cut?(text)
    text.b.end_with?(CUT_MARK)
  end

  # The lines to compare, lazily: no blank ones, every run of spaces is one space, and a paragraph
  # is cut into its sentences, so one changed word does not mark the whole paragraph as changed.
  def self.lines(text)
    clean(text).each_line.lazy.flat_map { |line| line.squish.scan(SENTENCE).map(&:rstrip) }
  end
end
