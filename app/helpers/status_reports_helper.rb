# The numbers and links of the admin status page (StatusReport).
module StatusReportsHelper
  GITHUB_RESULTS = {
    "works" => [ "works", :success ],
    "rejected" => [ "rejected", :danger ],
    "no_answer" => [ "no answer", :warning ],
    "not_set" => [ "not set", :neutral ]
  }.freeze
  # yt-dlp has a release every few weeks. Sites change faster than that.
  OLD_AFTER = 60.days

  # GitHub sends the end of a token as text, such as "2027-12-20 00:00:00 UTC".
  def token_expiry(text)
    time_label(Time.zone.parse(text)) || text
  rescue ArgumentError
    text
  end

  # "12% (3 of 25)", with a link to the archives when there are some. The report counts from the start
  # of a day in UTC, so the link has that time: the list reads a day in the zone of the reader.
  def failure_rate(count, total, filters)
    return tag.span("none", class: "text-ink-faint") if total.zero?

    text = "#{number_to_percentage(100.0 * count / total, precision: 1, strip_insignificant_zeros: true)} (#{number_with_delimiter(count)} of #{number_with_delimiter(total)})"
    count.zero? ? text : link_to(text, archives_path(**filters, from: "#{filters[:from]}T00:00:00Z"), class: "link")
  end

  # The names in any of the windows, the ones that fail most in the longest window first.
  def failure_names(windows, list, count)
    windows.reverse.flat_map { |window| window[list].sort_by { |row| [ -row[count], row["name"] ] } }.pluck("name").uniq
  end

  # yt-dlp's version is the date of its release.
  def old_tool?(tool)
    tool["name"] == "yt-dlp" && tool["version"].present? && Date.strptime(tool["version"].first(10), "%Y.%m.%d") < OLD_AFTER.ago
  rescue Date::Error
    false
  end
end
