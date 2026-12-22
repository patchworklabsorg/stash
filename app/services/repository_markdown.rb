# The README of an archived repository as HTML, for the sandboxed frame. READMEs use raw HTML a lot,
# so it is rendered and then sanitized: a list of tags and attributes stays, the rest goes. The
# policy of the frame (SandboxedContent) is the second layer.
#
# Nothing in the result makes a request. An image becomes its alt text, because the frame has no
# network. A link stays only when it is an absolute http or https URL, and opens in a new tab. A
# relative link points into the repository, not into Stash, so it becomes plain text.
#
# A README that is past MAX_BYTES or that a parser refuses (it nests too deep) gives nil, and the
# frame shows its text. The limit is there for the time: a hostile megabyte takes 20 seconds.
class RepositoryMarkdown
  MAX_BYTES = 256.kilobytes

  OPTIONS = {
    parse: { smart: false },
    render: { unsafe: true, hardbreaks: false, github_pre_lang: false },
    extension: { table: true, strikethrough: true, autolink: true, tasklist: true, tagfilter: false, header_ids: nil, shortcodes: true }
  }.freeze

  TAGS = %w[
    h1 h2 h3 h4 h5 h6 p br hr div span blockquote pre code kbd samp var b strong i em s del ins sub sup small mark q cite abbr
    ul ol li dl dt dd table caption thead tbody tfoot tr th td details summary a img input
  ].freeze
  ATTRIBUTES = %w[href alt title align colspan rowspan start open type checked].freeze
  # The scrubber keeps the text of a tag it removes. The text of these is not for a reader.
  DROPPED = "script, style, template, noscript, title, iframe, object, svg, math, textarea, select".freeze

  def self.call(markdown)
    return nil if markdown.bytesize > MAX_BYTES

    fragment = Loofah.html5_fragment(Commonmarker.to_html(markdown, options: OPTIONS, plugins: { syntax_highlighter: nil }))
    fragment.css(DROPPED).each(&:remove)
    scrubber = Rails::HTML::PermitScrubber.new
    scrubber.tags = TAGS
    scrubber.attributes = ATTRIBUTES
    fragment.scrub!(scrubber)
    fragment.css("img").each { |image| replace_with_text(image, image["alt"].present? ? "[image: #{image["alt"]}]" : "[image]") }
    fragment.css("input").each { |input| replace_with_text(input, input["checked"] ? "☑" : "☐") }
    fragment.css("a").each { |link| rewrite_link(link) }
    fragment.to_html.html_safe
  rescue Commonmarker::NestingDepthExceededError, ArgumentError => e
    Rails.logger.warn("readme: not rendered (#{e.class}: #{e.message})")
    nil
  end

  def self.replace_with_text(node, text)
    node.replace(Nokogiri::XML::Text.new(text, node.document))
  end

  def self.rewrite_link(link)
    if ApplicationController.helpers.http_url?(link["href"])
      link["target"] = "_blank"
      link["rel"] = "noopener noreferrer nofollow"
    else
      link.remove_attribute("href")
    end
  end
  private_class_method :replace_with_text, :rewrite_link
end
