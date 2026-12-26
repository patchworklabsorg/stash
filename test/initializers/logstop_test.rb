require "test_helper"

class LogstopTest < ActiveSupport::TestCase
  test "a bearer token and an email address do not reach a log line" do
    line = Rails.logger.formatter.call("INFO", Time.current, nil, "Authorization: Bearer abc.def-123 from ada@example.org")

    assert_includes line, "Bearer [FILTERED]"
    assert_no_match(/abc\.def|ada@example/, line)
  end
end
