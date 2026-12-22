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
      <p align="center"><img src="logo.png" alt="Logo"><br>Fast &amp; small</p>
      <!-- a note -->

      Press <kbd>Q</kbd> now<br/>or <img src=x onerror=alert(1)>later. `<b>code</b>`
    MD

    assert_includes html, "<p>My &lt;App&gt;<br>\n[image: Logo]<br>\nFast &amp; small</p>"
    assert_includes html, "Press Q now<br>or [image]later."
    assert_includes html, "<code>&lt;b&gt;code&lt;/b&gt;</code>"
    assert_not_includes html, "a note"
  end

  # The HTML parser opens each of the 380 tags again in every paragraph: 19 KB took 5 GB.
  test "tags that are not closed cost nothing" do
    readme = "<p>" + (1..380).map { |index| "<b a=#{index}>" }.join + "<p>x" * 4000
    started = Time.current

    assert_operator RepositoryMarkdown.call(readme).bytesize, :<, 100.kilobytes
    assert_operator RepositoryMarkdown.call("x " + readme).bytesize, :<, 100.kilobytes
    assert_operator Time.current - started, :<, 10
  end

  test "a table that makes a page of megabytes is not rendered" do
    assert_nil RepositoryMarkdown.call("#{"|a" * 5000}\n#{"|-" * 5000}\n#{"|x\n" * 70_000}")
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
