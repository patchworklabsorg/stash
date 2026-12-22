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
      <picture><source srcset="https://evil.example/s.png"><img src="https://evil.example/i.png" alt="A <b> logo"></picture>
      <video src="https://evil.example/v.mp4" poster="https://evil.example/p.png"></video>
    MD

    assert_includes html, "kept text"
    assert_includes html, "[image: A &lt;b&gt; logo]"
    %w[alert evil.example onclick onload style <script <iframe <svg <img <form <meta <base <link].each { |part| assert_not_includes html, part }
  end

  test "keeps absolute web links only, in a new tab" do
    html = RepositoryMarkdown.call(<<~MD)
      [web](https://example.org/a) [script](javascript:alert(1)) [data](data:text/html,x) [file](docs/a.md)
      [stash](/archives) [host](//evil.example/a) <a href="https://example.org/b" target="_top">top</a>
    MD
    links = Nokogiri::HTML5.fragment(html).css("a[href]")

    assert_equal %w[https://example.org/a https://example.org/b], links.pluck("href")
    links.each do |link|
      assert_equal "_blank", link["target"]
      assert_equal "noopener noreferrer nofollow", link["rel"]
    end
  end
end
