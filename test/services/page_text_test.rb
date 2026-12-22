require "test_helper"

class PageTextTest < ActiveSupport::TestCase
  test "clean keeps valid text without control characters" do
    assert_equal "a\nb\tc", PageText.clean("a\r\nb\tc\u0000\u001B\n")
    assert_equal "a\uFFFDb", PageText.clean("a\xFFb")
    assert_equal "Café 日本", PageText.clean("Café 日本".b), "a file from Active Storage is binary"
    assert_equal "", PageText.clean(nil)
    assert_equal "", PageText.clean([ "a" ])
  end

  test "lines drops blank lines and runs of spaces" do
    assert_equal [ "a b", "c" ], PageText.lines("  a \u00A0 b\n\n \nc\n").to_a
  end

  test "lines cuts at every sentence, so a new one does not move the others" do
    items = (1..30).map { |n| "Item #{n} is new." }
    assert_equal items, PageText.lines(items.join(" ")).to_a
    assert_equal [ "東京は晴れ。", *items ], PageText.lines("東京は晴れ。 #{items.join(" ")}").to_a
  end

  test "lines cuts a paragraph into sentences, and not numbers or addresses" do
    text = "Version 2.5.1 costs $3.50 at www.example.com/a?b=1 today. It was more expensive before that! Is this the last sentence?"
    assert_equal [ "Version 2.5.1 costs $3.50 at www.example.com/a?b=1 today.", "It was more expensive before that!",
      "Is this the last sentence?" ], PageText.lines(text).to_a
    assert_equal [ "x" * 1000, "x" * 1000, "x" * 500 ], PageText.lines("x" * 2500).to_a
    assert_equal text, PageText.lines(text).to_a.join(" ")
  end
end
