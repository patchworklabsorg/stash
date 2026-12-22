require "test_helper"

class PageTextTest < ActiveSupport::TestCase
  test "clean keeps valid text without control characters" do
    assert_equal "a\nb\tc", PageText.clean("a\r\nb\tc\u0000\u001B\n")
    assert_equal "a\uFFFDb", PageText.clean("a\xFFb")
    assert_equal "Café 日本", PageText.clean("Café 日本".b), "a file from Active Storage is binary"
    assert_equal "", PageText.clean(nil)
    assert_equal "", PageText.clean([ "a" ])
  end

  test "the fingerprint leaves out what changes on each load" do
    [ [ "Updated 3 minutes ago", "Updated 2 hours ago" ], [ "Posted 5h ago", "Posted 1 day ago" ], [ "Seen just now", "Seen a minute ago" ],
      [ "Last updated: 2026-12-21 10:11:12 UTC", "Last updated: 2026-12-22 01:02:03.45Z" ], [ "Rendered in 0.12 seconds", "rendered in 9 ms".capitalize ],
      [ "1,204 views", "1,300 views" ], [ "a  b\n\nc", "a b\nc" ] ].each do |one, two|
      assert_equal PageText.fingerprint(one), PageText.fingerprint(two.b), "#{one} / #{two}"
    end
  end

  test "the fingerprint keeps what can be a real change" do
    [ [ "Costs $3.50", "Costs $3.75" ], [ "Starts 7:00 PM", "Starts 8:00 PM" ], [ "Best lap 1:02:33", "Best lap 1:01:20" ],
      [ "Due 2026-12-22", "Due 2026-12-29" ],
      [ "Deadline: 2026-12-31 23:59:59 UTC", "Deadline: 2027-01-31 23:59:59 UTC" ], [ "Deadline updated: 2026-12-31 23:59:59 UTC", "Deadline updated: 2027-01-31 23:59:59 UTC" ],
      [ "New prices as of 2027-01-01 00:00:00", "New prices as of 2027-06-01 00:00:00" ], [ "March 14, 2026 Online", "March 14, 2027 Online" ],
      [ "Tickets: $15 online, $20 at the door", "Tickets: $25 online, $20 at the door" ], [ "We had 500 visitors", "We had 50,000 visitors" ], [ "東京は晴れ", "大阪は曇り" ], [ "3 agoras", "4 agoras" ], [ "a\nb", "b\na" ] ].each do |one, two|
      assert_not_equal PageText.fingerprint(one), PageText.fingerprint(two), "#{one} / #{two}"
    end
  end

  test "a text that is empty or was cut has no fingerprint" do
    assert_nil PageText.fingerprint(nil)
    assert_nil PageText.fingerprint("")
    assert_nil PageText.fingerprint("a\n#{PageText::CUT_MARK}")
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
