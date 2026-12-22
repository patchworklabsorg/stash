# The visible text of an archived page (page.txt, Capturers::Page), made safe to store and ready to
# compare. The text comes from the page, so it can hold anything: it is data, and a view escapes it.
module PageText
  # A sentence of a line: it ends at a full stop with a space after it, so "$3.50" and
  # "example.org" stay whole. Short sentences go with the next one, and a piece with no end is cut
  # at 1,000 characters. Both bounds keep the scan fast on a line made to be slow.
  SENTENCE = /\S.{19,999}?(?:(?<=[.!?])\s|(?<=。)|\z)|.{1,1000}/

  # Valid UTF-8 with no control characters but the tab and the line feed, or "" for a value that
  # is not a string (the page's own scripts can change what the browser answers). Active Storage
  # gives a file as binary: page.txt is always UTF-8.
  def self.clean(text)
    return "" unless text.is_a?(String)

    text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
    text.encode("UTF-8", invalid: :replace, undef: :replace).scrub.gsub(/\r\n?/, "\n")
      .gsub(/[\u0000-\u0008\u000B-\u001F\u007F]/, "").strip
  end

  # The lines to compare, lazily: no blank ones, every run of spaces is one space, and a paragraph
  # is cut into its sentences, so one changed word does not mark the whole paragraph as changed.
  def self.lines(text)
    clean(text).each_line.lazy.flat_map { |line| line.squish.scan(SENTENCE).map(&:strip) }.reject(&:empty?)
  end
end
