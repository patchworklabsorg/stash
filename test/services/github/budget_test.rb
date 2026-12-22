require "test_helper"
require "support/fake_weave"

class Github::BudgetTest < ActiveSupport::TestCase
  include FakeWeave

  URL = "https://api.github.com/repos/someone/project".freeze

  setup { freeze_time }

  # The time the looks wait until after GitHub gave this answer, or nil.
  def resume_after(status: 200, body: "{}", **headers)
    stub_request(:get, URL).to_return(status: status, body: body, headers: headers.transform_keys { |key| key.to_s.tr("_", "-") })
    with_memory_cache do
      Github::Api.request(:get, "/repos/someone/project")
      Github::Budget.check!
      nil
    rescue Github::Budget::Low => e
      e.resume_at
    end
  end

  def limit(remaining, of: 5000, reset: 20.minutes.from_now)
    { x_ratelimit_limit: of.to_s, x_ratelimit_remaining: remaining.to_s, x_ratelimit_reset: reset.to_i.to_s }
  end

  test "a fifth of the hour's requests is kept" do
    assert_nil resume_after(**limit(1000))
    assert_equal 20.minutes.from_now, resume_after(**limit(999))
    assert_equal 20.minutes.from_now, resume_after(**limit(11, of: 60))
  end

  test "an answer without rate limit headers gives no pause" do
    assert_nil resume_after
    assert_nil resume_after(status: 403)
  end

  test "a refusal says how long to wait" do
    assert_equal 90.seconds.from_now, resume_after(status: 403, retry_after: "90", **limit(4000))
    assert_equal 20.minutes.from_now, resume_after(status: 403, **limit(0))
    assert_equal 1.minute.from_now, resume_after(status: 429)
    assert_equal 1.minute.from_now, resume_after(status: 403, body: "You have exceeded a secondary rate limit.", **limit(4000))
  end

  test "the wait is between a minute and an hour" do
    assert_equal 1.minute.from_now, resume_after(**limit(0, reset: 1.minute.ago))
    assert_equal 1.hour.from_now, resume_after(status: 429, retry_after: "86400")
  end

  test "the limit in a 401 is not the token's limit" do
    assert_nil resume_after(status: 401, **limit(0, of: 60))
  end
end
