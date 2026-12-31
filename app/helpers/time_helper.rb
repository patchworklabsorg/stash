# The one way to show a time on a page. The rule is "Times are local" in the Patchwork design guide,
# and the helper is Weave's.
#
#   time_label(archive.created_at)             -> <time datetime="...">Oct 25, 2026</time>
#   time_label(archive.created_at, :datetime)  -> "Oct 25, 2026, 11:38 AM EDT"
#   time_text(archive.created_at)              -> the same as plain text, for a title attribute
#
# A time shows in the zone of the reader, with the name of the zone. The title has the UTC time, so
# two people in different zones can compare. The datetime attribute is always UTC.
#
# A day that a person picks on a page is a day in the same zone (Follow.ends_at_for, ArchiveFilter), and
# zone_hint names it next to the field. Only this helper knows the zone: Time.zone stays UTC, because
# the API, the logs and the admin counts use UTC.
module TimeHelper
  # shared/_time_zone writes the zone of the browser to this cookie on every full page load.
  COOKIE = :tz
  FORMATS = { date: "%b %-d, %Y", datetime: "%b %-d, %Y, %-I:%M %p %Z" }.freeze
  UTC_FORMAT = "%b %-d, %Y, %H:%M UTC"

  def time_label(time, style = :date, **options)
    return if time.nil?

    tag.time(time_text(time, style), datetime: time.utc.iso8601, title: time.utc.strftime(UTC_FORMAT), **options)
  end

  def time_text(time, style = :datetime)
    time&.in_time_zone(viewer_time_zone)&.strftime(FORMATS.fetch(style))
  end

  # The end of a day that a person picked, for the message after a save: "Oct 12, 2026, 11:59 PM EDT
  # (Oct 13, 2026, 03:59 UTC)". A wrong zone is easy to see in it.
  def time_with_utc(time)
    "#{time_text(time)} (#{time.utc.strftime(UTC_FORMAT)})"
  end

  # The last moment of a date in a zone. Not end_of_day: where the clock goes back at midnight, the last
  # hour of the day comes twice, and end_of_day is the end of the first one.
  def self.end_of_date(date, zone)
    date.tomorrow.in_time_zone(zone) - Rational(1, 1_000_000)
  end

  # Which days the date fields of a page mean.
  def zone_hint
    name = viewer_time_zone.tzinfo.name
    name == "Etc/UTC" ? "Days are in UTC." : "Days are in your time zone, #{name.tr("_", " ")}."
  end

  # The zone of the cookie, or UTC when there is none or the tz database does not know it.
  def viewer_time_zone
    @viewer_time_zone ||= ActiveSupport::TimeZone[cookies[COOKIE].to_s.scrub("").first(64).presence || "UTC"] || ActiveSupport::TimeZone["UTC"]
  end
end
