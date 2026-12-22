# The one way to show a time on a page. The rule is "Times are local" in the Patchwork design guide,
# and the helper is Weave's.
#
#   time_label(archive.created_at)             -> <time datetime="...">Oct 25, 2026</time>
#   time_label(archive.created_at, :datetime)  -> "Oct 25, 2026, 11:38 AM EDT"
#   day_label(follow.ends_at)                 -> the day in UTC, for a day that a person picked
#   time_text(archive.created_at)              -> the same as plain text, for a title attribute
#
# A time shows in the zone of the reader, with the name of the zone. The title has the UTC time, so
# two people in different zones can compare. The datetime attribute is always UTC. Only this helper
# knows the zone: Time.zone stays UTC, because the filters and the admin counts use days in UTC.
module TimeHelper
  # shared/_time_zone writes the zone of the browser to this cookie on every full page load.
  COOKIE = :tz
  FORMATS = { date: "%b %-d, %Y", datetime: "%b %-d, %Y, %-I:%M %p %Z" }.freeze
  UTC_FORMAT = "%b %-d, %Y, %H:%M UTC"

  def time_label(time, style = :date, **options)
    return if time.nil?

    tag.time(time_text(time, style), datetime: time.utc.iso8601, title: time.utc.strftime(UTC_FORMAT), **options)
  end

  # A picked day ends at the end of the day in UTC. In a zone east of UTC that is already the next day,
  # so this day does not move with the reader.
  def day_label(time)
    tag.time(time.utc.strftime(FORMATS[:date]), datetime: time.utc.iso8601, title: time.utc.strftime(UTC_FORMAT))
  end

  def time_text(time, style = :datetime)
    time&.in_time_zone(viewer_time_zone)&.strftime(FORMATS.fetch(style))
  end

  # The zone of the cookie, or UTC when there is none or the tz database does not know it.
  def viewer_time_zone
    @viewer_time_zone ||= ActiveSupport::TimeZone[cookies[COOKIE].to_s.scrub("").first(64).presence || "UTC"] || ActiveSupport::TimeZone["UTC"]
  end
end
