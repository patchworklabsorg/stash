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

  test "events and Hugging Face captures have a thread of their own each, and every other queue shares the rest" do
    schedulers = GoodJob::Configuration.new({}).queue_string.split(";")

    assert_equal [ "-events,huggingface", "events:1", "huggingface:1" ], schedulers
    assert_equal({ exclude: [ "events", "huggingface" ] }, GoodJob::Job.queue_parser(schedulers.first))
    assert_equal "events", EventDeliveryJob.new.queue_name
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

  test "the worker's cron looks for stuck archives every ten minutes" do
    entry = Rails.application.config.good_job[:cron][:stuck_archives]

    assert_equal "StuckArchivesJob", entry[:class]
    assert_equal "*/10 * * * *", entry[:cron]
    assert_nothing_raised { entry[:class].constantize }
  end

  test "the worker's cron looks at the sources, one run at a time" do
    entry = Rails.application.config.good_job[:cron][:sources]

    assert_equal "SourcesJob", entry[:class]
    assert_equal [ 1 ], SourcesJob.good_job_concurrency_rules.map(&:total_limit)
  end

  test "the worker's cron counts for the admin status page every hour" do
    entry = Rails.application.config.good_job[:cron][:status_reports]

    assert_equal "StatusReportsJob", entry[:class]
    assert_equal "7 * * * *", entry[:cron]
    assert_equal StatusReport::NAMES.sort, StatusReportsJob::CHECKS.keys.sort
  end
end
