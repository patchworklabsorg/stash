require "test_helper"

class StatusReports::FailuresTest < ActiveSupport::TestCase
  def window(days)
    StatusReports::Failures.call[:windows].find { |window| window[:days] == days }
  end

  test "each number is the number of archives behind its link" do
    create_archive_with_captures({ "git" => "done", "page" => "failed" }, url: "https://example.org/1")
    create_archive_with_captures({ "git" => "failed", "page" => "failed" }, url: "https://example.org/2")
      .captures.find_by(method_name: "git").update!(error_code: "blocked")
    create_archive_with_captures({ "page" => "done", "document" => "skipped" }, url: "https://example.org/3")
    # It still runs, and the list already has it for the capture that failed.
    create_archive_with_captures({ "git" => "failed", "page" => "running" }, url: "https://example.org/4")
    create_archive_with_captures({ "page" => "failed" }, url: "https://example.org/5").update_columns(created_at: 20.days.ago)
    # The rerun worked, so the first failure no longer counts.
    rerun = create_archive_with_captures({ "page" => "failed" }, url: "https://example.org/6")
    rerun.captures.create!(method_name: "page", status: "done", attempt: 2)
    rerun.refresh_status!

    week = window(7)
    assert_equal [ 5, 1, 1 ], week.values_at(:archives, :failed, :partial)
    assert_equal({ "git" => [ 2, 3 ], "page" => [ 2, 4 ] }, week[:methods].to_h { |row| [ row[:name], row.values_at(:failed, :finished) ] })
    assert_equal({ "blocked" => 1, "tool_failed" => 2 }, week[:problems].to_h { |row| row.values_at(:name, :count) })
    assert_equal [ 6, 2, 1 ], window(30).values_at(:archives, :failed, :partial)

    [ 7, 30 ].each do |days|
      data = window(days)
      counts = { { status: "failed" } => data[:failed], { status: "partial" } => data[:partial] }
      data[:methods].each { |row| counts[{ failed_method: row[:name] }] = row[:failed] }
      data[:problems].each { |row| counts[{ error_code: row[:name] }] = row[:count] }
      counts.each do |filters, count|
        assert_equal count, ArchiveFilter.new(filters.merge(from: data[:from]).with_indifferent_access).apply(Archive.all).count, [ days, filters ].inspect
      end
    end
  end
end
