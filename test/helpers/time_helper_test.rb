require "test_helper"

class TimeHelperTest < ActionView::TestCase
  tests TimeHelper

  setup { @time = Time.utc(2026, 10, 13, 3, 5) }

  test "a time shows in the zone of the cookie, names it, and has UTC in the title" do
    cookies[:tz] = "America/New_York"

    assert_dom_equal '<time datetime="2026-10-13T03:05:00Z" title="Oct 13, 2026, 03:05 UTC">Oct 12, 2026, 11:05 PM EDT</time>',
      time_label(@time, :datetime)
    assert_match ">Oct 12, 2026<", time_label(@time)
  end

  test "UTC without a cookie, and with one that the tz database does not know" do
    [ nil, "", "Mars/Olympus", "<script>" * 40, "\xFF" ].each do |zone|
      @viewer_time_zone = nil
      cookies[:tz] = zone
      assert_equal "Oct 13, 2026, 3:05 AM UTC", time_text(@time)
    end
  end

  test "the hint of a date field names the zone of the reader, or UTC" do
    { "America/New_York" => "Days are in your time zone, America/New York.", nil => "Days are in UTC.",
      "UTC" => "Days are in UTC.", "Mars/Olympus" => "Days are in UTC." }.each do |zone, hint|
      @viewer_time_zone = nil
      cookies[:tz] = zone
      assert_equal hint, zone_hint
    end
  end

  test "nothing for no time" do
    assert_nil time_label(nil)
    assert_nil time_text(nil)
  end
end
