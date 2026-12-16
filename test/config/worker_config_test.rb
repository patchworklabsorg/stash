require "test_helper"

# The worker boots without deprecation or missing-gem warnings.
class WorkerConfigTest < ActiveSupport::TestCase
  test "GoodJob gets its thread count through the threads option, not the deprecated max_threads" do
    config = Rails.application.config.good_job

    assert_equal 2, config[:threads]
    assert_not config.key?(:max_threads)
  end

  test "Active Storage makes no image variants" do
    assert_equal :disabled, ActiveStorage.variant_processor
  end
end
