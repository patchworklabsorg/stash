require "test_helper"

class SourcesJobTest < ActiveJob::TestCase
  # Runs the job with a fake look. Returns the URLs it looked at.
  def run_job(answer = "live")
    urls = []
    look = lambda do |url|
      urls << url
      answer.respond_to?(:call) ? answer.call(url) : answer
    end
    stub_method(Sources::Look, :call, look) { SourcesJob.perform_now }
    urls
  end

  def due(url, at: 1.minute.ago)
    create_archive(url: url).tap { |archive| archive.update!(source_next_check_at: at) }
  end

  test "each distinct URL gets one look, and none again within a week" do
    due("https://example.org/a")
    due("https://example.org/a?utm_source=x")
    due("https://example.org/never", at: nil)
    create_archive(url: "https://example.org/new")

    assert_equal 2, run_job.size
    assert_empty run_job
    travel 7.days + 1.minute
    assert_equal 3, run_job.size
  end

  test "one run looks at a few sources of one host, and the other hosts still get a look" do
    6.times { |i| due("https://example.org/#{i}", at: (10 - i).minutes.ago) }
    due("https://other.example/")

    urls = run_job

    assert_equal SourcesJob::PER_HOST + 1, urls.size
    assert_includes urls, "https://other.example/"
    assert_includes urls, "https://example.org/0"
    assert_equal %w[https://example.org/4 https://example.org/5], run_job
  end

  test "a run starts no new look after its time budget" do
    due("https://example.org/a", at: 2.minutes.ago)
    due("https://example.org/b")

    assert_equal [ "https://example.org/a" ], run_job(->(_url) { travel(SourcesJob::RUN_BUDGET + 1.second) && nil })
  end

  test "a source that raises waits a week, and the others still get a look" do
    bad = due("https://example.org/bad", at: 2.minutes.ago)
    good = due("https://example.org/good")

    run_job(->(url) { url.end_with?("bad") ? raise("boom") : "live" })

    assert_operator bad.reload.source_next_check_at, :>, 6.days.from_now
    assert_equal "unknown", bad.source_state
    assert_equal "live", good.reload.source_state
  end
end
