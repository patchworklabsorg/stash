require "test_helper"

class StatusReportsControllerTest < ActionDispatch::IntegrationTest
  def store(name, data, now: Time.current)
    StatusReport.store!(name, data, now: now)
  end

  def capture_job(**attributes)
    GoodJob::Job.create!(id: SecureRandom.uuid, active_job_id: SecureRandom.uuid, queue_name: "captures",
      job_class: "CaptureJob", serialized_params: {}, scheduled_at: Time.current, **attributes)
  end

  test "an admin sees every section after a run of the job" do
    archive = create_archive_with_captures({ "git" => "failed", "page" => "done" })
    stub_method(StatusReports::Tools, :call, { tools: [ { name: "yt-dlp", version: "2020.01.02" }, { name: "gallery-dl", error: "gallery-dl is not installed" } ] }) do
      with_env("GITHUB_TOKEN" => nil) { StatusReportsJob.perform_now }
    end
    sign_in_as(:admin)

    get status_report_path

    assert_response :success
    from = "#{7.days.ago.utc.to_date.iso8601}T00:00:00Z"
    assert_select "a[href=?]", archives_path(status: "partial", from: from), text: "100% (1 of 1)"
    assert_select "a[href=?]", archives_path(failed_method: "git", from: from), text: "100% (1 of 1)"
    assert_select "a[href=?]", archives_path(error_code: "tool_failed", from: from)
    assert_select "a[href=?]", archives_path(kind: archive.kind)
    heads = css_select("section[aria-labelledby=failures-title] thead").map { |head| head.css("th").map { |th| th.text.strip } }
    days = StatusReport.find_by!(name: "failures").data["windows"].map { |window| "#{window["days"]} days" }
    assert_equal [ [ "Archives", *days ], [ "Capture method", *days ], [ "Problem", *days ] ], heads
    assert_select ".badge", text: "old"
    assert_select ".badge", text: "missing"
    assert_select ".badge", text: "not set"
    assert_select ".callout-title", count: 0
  end

  test "the page counts no stored file and no finished archive" do
    StatusReportsJob::CHECKS.slice("storage", "failures", "follows").each { |name, check| store(name, check.call) }
    sign_in_as(:admin)
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| queries << payload[:sql] }

    get status_report_path

    assert_response :success
    assert_empty(queries.grep(/FROM "(artifacts|captures|follows|audit_events)"/))
    queries.grep(/FROM "archives"/).each { |sql| assert_includes sql, '"archives"."status" IN' }
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  test "the page shows the stuck archives and the depth of the capture queue" do
    stuck = create_archive(url: "https://example.org/stuck")
    stuck.update_columns(updated_at: 1.day.ago)
    create_archive(url: "https://example.org/fresh")
    capture_job(scheduled_at: 3.hours.ago)
    capture_job
    # The worker of this one died: nothing holds its lock.
    capture_job(performed_at: 2.hours.ago, scheduled_at: 5.hours.ago)
    capture_job(scheduled_at: 1.hour.from_now)
    capture_job(performed_at: 1.day.ago, finished_at: 1.day.ago)
    capture_job(queue_name: "events", scheduled_at: 1.minute.ago)
    running = capture_job(performed_at: Time.current, scheduled_at: 6.hours.ago)
    sign_in_as(:admin)

    running.with_advisory_lock { get status_report_path }

    assert_equal %w[3 1], css_select(".stat-value").first(2).map(&:text)
    assert_includes css_select(".stat-value")[2].text, "5 hours"
    assert_select "a[href=?]", archive_path(stuck)
    assert_not_includes response.body, "https://example.org/fresh"
  end

  test "the page says which reports are old or missing" do
    store("github", { result: "works" }, now: 26.hours.ago)
    sign_in_as(:admin)

    get status_report_path
    assert_select ".callout-title", text: "Old or missing: storage, failures, follows, tools"

    store("github", { result: "rejected" }, now: 28.hours.ago)
    get status_report_path
    assert_select ".callout-title", text: "Old or missing: storage, failures, follows, github, tools"
    assert_select ".badge-danger", text: "rejected"
  end

  test "nobody else sees the page" do
    get status_report_path
    assert_redirected_to sign_in_path

    %i[viewer archivist].each do |role|
      sign_in_as(role)
      get status_report_path
      assert_response :forbidden
      get archives_path
      assert_select "a[href=?]", status_report_path, count: 0
    end
  end
end
