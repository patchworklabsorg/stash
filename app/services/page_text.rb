# The visible text of an archived page (page.txt, Capturers::Page), made safe to store and ready to
# compare. The text comes from the page, so it can hold anything: it is data, and a view escapes it.
module PageText
  # A line longer than this is cut into its sentences, so one changed word in a long paragraph
  # does not mark the whole paragraph as changed.
  LONG_LINE = 200
  # The longest piece of a line with no sentence end in it.
  MAX_PIECE = 1_000

  # Valid UTF-8 with no control characters but the tab and the line feed, or "" for a value that
  # is not a string (the page's own scripts can change what the browser answers).
  def self.clean(text)
    return "" unless text.is_a?(String)

    text.encode("UTF-8", invalid: :replace, undef: :replace).scrub.gsub(/\r\n?/, "\n")
      .gsub(/[\u0000-\u0008\u000B-\u001F\u007F]/, "").strip
  end

  # The lines to compare: no blank ones, and every run of spaces is one space.
  def self.lines(text)
    clean(text).each_line.flat_map do |line|
      line = line.squish
      next [] if line.empty?
      next [ line ] if line.length <= LONG_LINE

      line.split(/(?<=[.!?。])\s*(?=\S)/).flat_map { |sentence| sentence.scan(/.{1,#{MAX_PIECE}}/o) }
    end
  end
end
