# The README of an archived repository as HTML, for the sandboxed frame. The README is hostile, so:
#   - Raw HTML in it never reaches the HTML parser or the page. A parser can need gigabytes for a few
#     kilobytes of tags that are not closed. The text of the raw HTML stays, without the tags.
#   - The HTML that Commonmarker makes is sanitized: a list of tags and attributes stays. The policy
#     of the frame (SandboxedContent) is the next layer.
#   - Nothing in the result makes a request. An image becomes its alt text, because the frame has no
#     network. A link stays only when it is an absolute http or https URL, and opens in a new tab. A
#     relative link points into the repository, not into Stash, so it becomes plain text.
#
# A README that is past a limit or that nests too deep gives nil, and the frame shows its text.
class RepositoryMarkdown
  # The limits keep the worst input that is known under 300 MB and 2 seconds.
  MAX_BYTES = 128.kilobytes
  # A short table can make a long page: Commonmarker fills in the cells that a row lacks.
  MAX_HTML_BYTES = 192.kilobytes
  MAX_SECONDS = 5

  # `unsafe` writes the raw HTML nodes as they are. Each one is rewritten first (#neutralize).
  OPTIONS = {
    parse: { smart: false },
    render: { unsafe: true, hardbreaks: false, github_pre_lang: false },
    extension: { table: true, strikethrough: true, autolink: true, tasklist: true, tagfilter: false, header_ids: nil, shortcodes: true }
  }.freeze

  TAGS = %w[h1 h2 h3 h4 h5 h6 p br hr blockquote pre code strong em del ul ol li table thead tbody tr th td a img input].freeze
  ATTRIBUTES = %w[href alt title align start type checked].freeze

  # The content of these is not for a reader. An element that is not closed goes to the end.
  UNREADABLE_HTML = %r{<!--.*?(?:-->|\z)|<(script|style|template|svg|math|iframe|object|title)\b.*?(?:</\1\s*>|\z)}mi
  LINE_END_HTML = %r{<br\s*/?>|</(?:p|div|h[1-6]|li|tr|summary)\s*>}i

  # Only what can be a tag: the "<" in "x < 5" is text.
  ANY_TAG = %r{</?[a-z][^<>]*>|<[!?][^<>]*>}i

  class << self
    def call(markdown)
      return nil if markdown.bytesize > MAX_BYTES

      Timeout.timeout(MAX_SECONDS) do
        document = Commonmarker.parse(markdown, options: OPTIONS)
        document.walk { |node| neutralize(node) }
        html = document.to_html(options: OPTIONS, plugins: { syntax_highlighter: nil })
        sanitize(html) if html.bytesize <= MAX_HTML_BYTES
      end
    rescue Commonmarker::NestingDepthExceededError, Regexp::TimeoutError, Timeout::Error, ArgumentError, EncodingError => e
      Rails.logger.warn("readme: not rendered (#{e.class}: #{e.message})")
      nil
    end

    private

    # Puts escaped text in place of raw HTML.
    def neutralize(node)
      case node.type
      when :html_block
        lines = text_of(node.literal).lines.map(&:squish).compact_blank
        node.literal = lines.empty? ? "\n" : "<p>#{lines.map { |line| ERB::Util.html_escape(line) }.join("<br>\n")}</p>\n"
      when :html_inline
        node.literal = node.literal.match?(/\A<br\b/i) ? "<br>" : ERB::Util.html_escape(text_of(node.literal))
      end
    end

    def text_of(html)
      text = html.gsub(UNREADABLE_HTML, "").gsub(/<img\b[^<>]*>/i) { |tag| image_text(tag[/\salt\s*=\s*"([^"]*)"/i, 1] || tag[/\salt\s*=\s*'([^']*)'/i, 1]) }
      unescape(text.gsub(LINE_END_HTML, "\n").gsub(ANY_TAG, ""))
    end

    # CGI knows &amp;, &lt;, &gt;, &quot; and the numbers. The table of Nokogiri has the other names.
    def unescape(text)
      text = text.gsub(/&(\w{2,8});/) do |entity|
        code = Nokogiri::HTML4::NamedCharacters[$1] unless %w[amp lt gt quot].include?($1)
        code ? [ code ].pack("U") : entity
      end
      # A number can name half of a character (&#xD800;), which is not valid text.
      CGI.unescapeHTML(text).scrub
    end

    def image_text(alt)
      alt.present? ? "[image: #{alt}]" : "[image]"
    end

    def sanitize(html)
      fragment = Loofah.html5_fragment(html)
      scrubber = Rails::HTML::PermitScrubber.new
      scrubber.tags = TAGS
      scrubber.attributes = ATTRIBUTES
      fragment.scrub!(scrubber)
      # One query: each one costs a second for a long document.
      fragment.css("img, input, a").each do |node|
        case node.name
        when "img" then replace_with_text(node, image_text(node["alt"]))
        when "input" then replace_with_text(node, node["checked"] ? "☑" : "☐")
        else rewrite_link(node)
        end
      end
      fragment.to_html.html_safe
    end

    def replace_with_text(node, text)
      node.replace(Nokogiri::XML::Text.new(text, node.document))
    end

    def rewrite_link(link)
      if ApplicationController.helpers.http_url?(link["href"])
        link["target"] = "_blank"
        link["rel"] = "noopener noreferrer nofollow"
      else
        link.remove_attribute("href")
      end
    end
  end
end
