require "test_helper"

class SourceHighlighterTest < ActiveSupport::TestCase
  test "marks the tokens of a known language" do
    assert_includes SourceHighlighter.call("def call = 1\n", filename: "a.rb"), '<span class="k">def</span>'
  end

  test "escapes every token, in a known and in an unknown language" do
    hostile = %(x = "</span><script>alert(1)</script>" # <img src=x onerror=alert(1)>\n)

    %w[a.rb a.html a.md a.js a.php a.txt a.unknown Dockerfile].each do |filename|
      html = SourceHighlighter.call(hostile, filename: filename)
      assert_predicate html, :html_safe?
      assert_equal %w[span], (Nokogiri::HTML5.fragment(html).css("*").map(&:name) | %w[span]), filename
      assert_equal hostile, Nokogiri::HTML5.fragment(html).text, filename
    end
  end

  test "a text that takes too long is plain" do
    stub_method(SourceHighlighter, :max_seconds, -1) do
      assert_equal "def &lt;b&gt;", SourceHighlighter.call("def <b>", filename: "a.rb")
    end
  end

  test "a large text is plain" do
    assert_not_includes SourceHighlighter.call("def a = 1\n" * 60_000, filename: "a.rb"), "<span"
  end
end
