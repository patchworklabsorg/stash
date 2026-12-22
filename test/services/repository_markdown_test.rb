require "test_helper"

class RepositoryMarkdownTest < ActiveSupport::TestCase
  test "renders GitHub Markdown" do
    html = RepositoryMarkdown.call("# Title\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] done\n- [ ] open\n\n```ruby\nputs 1\n```\n")

    assert_includes html, "<h1>Title</h1>"
    assert_includes html, "<td>1</td>"
    assert_includes html, "☑"
    assert_includes html, "☐"
    assert_includes html, "puts 1"
  end

  test "removes everything that runs or loads" do
    html = RepositoryMarkdown.call(<<~MD)
      <script>alert(1)</script>
      <p onclick="alert(1)" style="background:url(https://evil.example/a)">kept text</p>
      <iframe src="https://evil.example"></iframe><object data="https://evil.example"></object>
      <svg onload="alert(1)"><script>alert(1)</script></svg>
      <style>@import "https://evil.example/a.css";</style>
      <link rel="stylesheet" href="https://evil.example/a.css"><meta http-equiv="refresh" content="0;url=https://evil.example">
      <base href="https://evil.example/"><form action="https://evil.example"><button>Go</button></form>
      <picture><source srcset="https://evil.example/s.png"><img src="https://evil.example/i.png" alt="A logo"></picture>
      <video src="https://evil.example/v.mp4" poster="https://evil.example/p.png"></video>
    MD

    assert_includes html, "kept text"
    assert_includes html, "[image: A logo]"
    %w[alert evil.example onclick onload style <script <iframe <svg <img <form <meta <base <link].each { |part| assert_not_includes html, part }
  end

  test "keeps the text of raw HTML, without its tags" do
    html = RepositoryMarkdown.call(<<~MD)
      <h1 align="center">My &lt;App&gt;</h1>
      <p align="center"><img src="logo.png" alt="Logo"><br>Fast &amp; small &copy;&nbsp;2026 &amp;copy; &#8212; &bogus;</p>
      <!-- a note -->

      Press <kbd>Q</kbd> now<br/>or <img src=x onerror=alert(1)>later. `<b>code</b>`
    MD

    assert_includes html, "<p>My &lt;App&gt;<br>\n[image: Logo]<br>\nFast &amp; small © 2026 &amp;copy; — &amp;bogus;</p>"
    assert_includes html, "Press Q now<br>or [image]later."
    assert_includes html, "<code>&lt;b&gt;code&lt;/b&gt;</code>"
    assert_not_includes html, "a note"
  end

  test "keeps a plain < in raw HTML, and a number that is not a character" do
    assert_includes RepositoryMarkdown.call("<p>if x < 5 and y > 3</p>"), "if x &lt; 5 and y &gt; 3"
    assert_includes RepositoryMarkdown.call('x <img alt="a &#xDFFF;">'), "[image: a "
    assert_includes RepositoryMarkdown.call("<p>b &#xD800;</p>"), "<p>b "
  end

  # An HTML parser opens each of the 390 tags again in every paragraph: 19 KB took 5 GB. So the test
  # looks at what the parser gets, and never gives it the tags: a fault must not fill the memory.
  test "raw HTML never reaches the HTML parser" do
    empty = Loofah.html5_fragment("")
    tags = (1..390).map { |index| "<b id=#{index}>" }.join
    [ "#{tags}#{"<p>x" * 20_000}", "x #{tags}#{"\n\nx <i>" * 9_000}", "<div>#{tags}</div>#{"<div>x</div>" * 5_000}" ].each do |readme|
      parsed = nil
      stub_method(Loofah, :html5_fragment, ->(html) { parsed = html; empty }) { RepositoryMarkdown.call(readme) }

      assert_operator parsed.scan(/<\w+/).uniq - %w[<p <br], :empty?
    end
  end

  test "a README past a limit is not rendered" do
    assert_nil RepositoryMarkdown.call("a" * (RepositoryMarkdown::MAX_BYTES + 1))
    assert_nil RepositoryMarkdown.call("a\n\n" * 40_000)
    assert_nil RepositoryMarkdown.call(">" * 100_000)
  end

  test "a table that makes a page of megabytes is not rendered" do
    assert_nil RepositoryMarkdown.call("#{"|a" * 200}\n#{"|-" * 200}\n#{"|x\n" * 1000}")
  end

  test "a link that is not a valid URL is plain text" do
    html = RepositoryMarkdown.call("[a](mailto:foo) [b](mailto:) [c](http://) mailto:me%40example.com")

    assert_not_includes html, "href"
  end

  test "keeps absolute web links only, in a new tab" do
    html = RepositoryMarkdown.call(<<~MD)
      [web](https://example.org/a) [script](javascript:alert(1)) [data](data:text/html,x) [file](docs/a.md)
      [stash](/archives) [host](//evil.example/a) <https://example.org/b> <a href="https://example.org/c" target="_top">raw</a>
    MD
    links = Nokogiri::HTML5.fragment(html).css("a[href]")

    assert_equal %w[https://example.org/a https://example.org/b], links.pluck("href")
    links.each do |link|
      assert_equal "_blank", link["target"]
      assert_equal "noopener noreferrer nofollow", link["rel"]
    end
  end
end
