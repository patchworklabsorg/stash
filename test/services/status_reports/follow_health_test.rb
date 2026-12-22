require "test_helper"

class StatusReports::FollowHealthTest < ActiveSupport::TestCase
  def follow(name, statuses = [], **attributes)
    follow, = Follow.start!(url: "https://example.org/#{name}", owner: "krater")
    statuses.each_with_index do |status, i|
      create_archive(url: follow.url, follow: follow).update_columns(status: status, created_at: i.days.ago,
        completed_at: (Time.current unless status == "running"))
    end
    follow.update_columns(attributes) if attributes.any?
    follow
  end

  test "counts the active follows, the ones near the limit and the ones that fail" do
    failing = follow("failing", %w[failed failed failed done])
    follow("running-again", %w[running failed failed done])
    failing_and_running = follow("failing-and-running", %w[running failed failed failed])
    follow("two-only", %w[failed failed])
    near = follow("near", archives_count: 90)
    follow("not-near", archives_count: 89)
    follow("stopped", %w[failed failed failed], stopped_at: Time.current, archives_count: 100)

    data = StatusReports::FollowHealth.call

    assert_equal [ 6, 100 ], data.values_at(:active, :limit)
    assert_equal [ 1, [ near.public_id ] ], [ data[:near_limit], data[:near_limit_list].pluck(:id) ]
    assert_equal 2, data[:failing]
    assert_equal [ failing, failing_and_running ].map(&:public_id).sort, data[:failing_list].pluck(:id).sort
  end
end
