# Counts and checks what the admin status page shows, and keeps each answer (StatusReport).
# GoodJob's cron runs it every hour (config/initializers/good_job.rb).
class StatusReportsJob < ApplicationJob
  queue_as :default
  # Before the captures: an admin reads the page when the queue is long.
  queue_with_priority(-10)
  # Each one returns the data to keep, or nil to keep the report that is there.
  CHECKS = {
    "storage" => StatusReports::Storage,
    "failures" => StatusReports::Failures,
    "follows" => StatusReports::FollowHealth,
    "github" => StatusReports::GithubCheck,
    "tools" => StatusReports::Tools
  }.freeze

  def perform
    CHECKS.each do |name, check|
      data = check.call
      StatusReport.store!(name, data) if data
    rescue StandardError => e
      # One check that fails must not stop the others. The page says how old the last answer is.
      Rails.logger.error("Status report #{name}: #{e.class}: #{e.message.to_s.first(300)}")
    end
  end
end
