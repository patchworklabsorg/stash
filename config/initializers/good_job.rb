# frozen_string_literal: true

Rails.application.configure do
  # Tests use Active Job's test adapter, so they can assert on enqueued jobs.
  config.active_job.queue_adapter = Rails.env.test? ? :test : :good_job

  config.good_job = {
    # GoodJob uses the same database and schema as the rest of Stash.
    active_record_parent_class: "CentralRecord",
    # Run jobs inside the web process in development; use a separate worker in production and staging.
    execution_mode: Rails.env.local? ? :async : :external,
    # Captures run Chromium, git, yt-dlp and LibreOffice. Two at a time is plenty for one host.
    # GoodJob 4.24 renamed its own option to `threads`. The env name stays GOOD_JOB_MAX_THREADS,
    # because the infra module sets it.
    threads: ENV.fetch("GOOD_JOB_MAX_THREADS", 2).to_i,
    poll_interval: ENV.fetch("GOOD_JOB_POLL_INTERVAL", 5).to_i,
    # Events to patch apps (EventDeliveryJob) have one thread of their own: an app that does not
    # answer never holds a capture thread, and a long capture never holds an event.
    # Large Hugging Face repositories have one too (CaptureJob).
    queues: ENV.fetch("GOOD_JOB_QUEUES", "-events,huggingface;events:1;huggingface:1"),
    # Cron runs in the worker (good_job start). Tests run no cron.
    enable_cron: !Rails.env.test?,
    cron: {
      # Each follow that is due gets one look (Follow, Follows::Check).
      follows: { cron: "*/5 * * * *", class: "FollowsJob", description: "Archive followed sources again" },
      # Each archive that a lost job left unfinished ends (Archive.stuck_after).
      stuck_archives: { cron: "*/10 * * * *", class: "StuckArchivesJob", description: "End archives whose job was lost" },
      # Each source that is due gets one look (SourcesJob, Sources::Check).
      sources: { cron: "3-59/15 * * * *", class: "SourcesJob", description: "Look if the originals are still there" },
      # The counts and the checks of the admin status page (StatusReport).
      status_reports: { cron: "7 * * * *", class: "StatusReportsJob", description: "Count and check for the admin status page" }
    },
    preserve_job_records: true,
    cleanup_preserved_jobs_before_seconds_ago: 14.days.to_i
  }
end
