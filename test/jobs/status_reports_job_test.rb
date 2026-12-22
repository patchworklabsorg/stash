require "test_helper"

class StatusReportsJobTest < ActiveJob::TestCase
  def run_job(**checks)
    all = StatusReportsJob::CHECKS.values.index_with { { ok: true } }.merge(checks.transform_keys { |name| StatusReportsJob::CHECKS.fetch(name.to_s) })
    all.reduce(-> { StatusReportsJob.perform_now }) { |inner, (check, value)| -> { stub_method(check, :call, value, &inner) } }.call
  end

  test "keeps one row for each check and replaces it" do
    run_job
    run_job(storage: { bytes: 2 })

    assert_equal StatusReport::NAMES.sort, StatusReport.pluck(:name).sort
    assert_equal({ "bytes" => 2 }, StatusReport.find_by!(name: "storage").data)
  end

  test "a check that fails keeps its last report and does not stop the others" do
    run_job
    StatusReport.update_all(reported_at: 1.day.ago)

    run_job(storage: -> { raise "down" })

    assert_equal [ "storage" ], StatusReport.where(reported_at: ..1.hour.ago).pluck(:name)
    assert_equal({ "ok" => true }, StatusReport.find_by!(name: "storage").data)
  end

  test "a check that answers nil keeps its last report" do
    run_job
    StatusReport.update_all(reported_at: 1.day.ago)

    run_job(github: nil)

    assert_equal [ "github" ], StatusReport.where(reported_at: ..1.hour.ago).pluck(:name)
  end
end
