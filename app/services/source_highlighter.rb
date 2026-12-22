# Source code as HTML with one <span class="..."> per token, for the file page. Rouge splits the
# text into tokens; the escaping is done here, for every token. The text is hostile and Rouge works
# with regular expressions, so a text that is large or takes too long is shown without colors.
class SourceHighlighter
  MAX_BYTES = 512.kilobytes
  MAX_SECONDS = 2

  # The tests swap this (stub_method).
  def self.max_seconds = MAX_SECONDS

  # `filename` picks the language. The text never does: a modeline in it would.
  def self.call(text, filename:)
    lexer = Rouge::Lexer.guesses(filename: filename).first if text.bytesize <= MAX_BYTES
    return ERB::Util.html_escape(text) unless lexer

    html = ActiveSupport::SafeBuffer.new
    # Timeout, not a clock check in the block: Rouge joins equal tokens before it gives them, so on
    # a hostile text the block may not run for minutes. Regexp.timeout ends a single slow match.
    Timeout.timeout(max_seconds) do
      lexer.new.lex(text) do |token, value|
        css = token.shortname.to_s
        html << (css.empty? ? value : ActionController::Base.helpers.tag.span(value, class: css))
      end
    end
    html
  rescue StandardError => e
    # Colors are optional: a timeout or a fault in a lexer must not hide the file.
    Rails.logger.warn("highlight: #{lexer} gave up (#{e.class})")
    ERB::Util.html_escape(text)
  end
end
