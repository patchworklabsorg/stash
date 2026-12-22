# Source code as HTML with one <span class="..."> per token, for the file page. Rouge splits the
# text into tokens; the escaping is done here, for every token. The text is hostile and Rouge works
# with regular expressions, so a text that is large or takes too long is shown without colors.
class SourceHighlighter
  MAX_BYTES = 512.kilobytes
  MAX_SECONDS = 2

  class Slow < StandardError; end

  # The tests swap this (stub_method).
  def self.max_seconds = MAX_SECONDS

  # `filename` picks the language. The text never does: a modeline in it would.
  def self.call(text, filename:)
    lexer = Rouge::Lexer.guesses(filename: filename).first if text.bytesize <= MAX_BYTES
    return ERB::Util.html_escape(text) unless lexer

    deadline = now + max_seconds
    html = ActiveSupport::SafeBuffer.new
    lexer.new.lex(text) do |token, value|
      raise Slow if now > deadline

      css = token.shortname.to_s
      html << (css.empty? ? value : ActionController::Base.helpers.tag.span(value, class: css))
    end
    html
  rescue StandardError => e
    # Colors are optional: a slow text, Regexp.timeout or a fault in a lexer must not hide the file.
    Rails.logger.warn("highlight: #{lexer} gave up (#{e.class})")
    ERB::Util.html_escape(text)
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  private_class_method :now
end
