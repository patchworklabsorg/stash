require "test_helper"

# The worker boots without deprecation or missing-gem warnings.
class WorkerConfigTest < ActiveSupport::TestCase
  test "GoodJob gets its thread count through the threads option, not the deprecated max_threads" do
    config = Rails.application.config.good_job
    expected = ENV.fetch("GOOD_JOB_MAX_THREADS", 2).to_i

    assert_equal expected, config[:threads]
    assert_not config.key?(:max_threads)
    # What the worker (good_job start) will use, read through GoodJob itself.
    assert_equal expected, GoodJob::Configuration.new({}).threads
  end

  test "Active Storage makes no image variants" do
    assert_equal :disabled, ActiveStorage.variant_processor
  end

  test "the worker's cron looks at the follows every five minutes" do
    entry = Rails.application.config.good_job[:cron][:follows]

    assert_equal "FollowsJob", entry[:class]
    assert_equal "*/5 * * * *", entry[:cron]
    assert_nothing_raised { entry[:class].constantize }
  end
end
