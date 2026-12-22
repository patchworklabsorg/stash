require "test_helper"

class PageTextTest < ActiveSupport::TestCase
  test "clean keeps valid text without control characters" do
    assert_equal "a\nb\tc", PageText.clean("a\r\nb\tc\u0000\u001B\n")
    assert_equal "a\uFFFDb", PageText.clean("a\xFFb")
    assert_equal "\u00e9", PageText.clean("\xC3\xA9".b.force_encoding("UTF-8"))
    assert_equal "", PageText.clean(nil)
    assert_equal "", PageText.clean([ "a" ])
  end

  test "lines drops blank lines and runs of spaces" do
    assert_equal [ "a b", "c" ], PageText.lines("  a \u00A0 b\n\n \nc\n")
  end

  test "lines cuts a long line into sentences, and a line with no sentence into pieces" do
    sentence = "word " * 30
    assert_equal 2, PageText.lines("#{sentence.strip}. #{sentence.strip}.").size
    assert_equal [ 1000, 1000, 500 ], PageText.lines("x" * 2500).map(&:length)
  end
end
