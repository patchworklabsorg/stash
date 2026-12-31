# The daily look at a followed page (Follows::Check). It captures the page in full, compares its
# visible text with the one of the follow's last archive (PageText.fingerprint), and then:
#
#   the same text  records "no change" on the follow (last_unchanged_at) and keeps no file. When the
#                  last archive is Follow.copy_every old, it keeps the files as the weekly copy, so a
#                  change outside the text (a picture, a frame) is not lost for longer than that.
#   another text   makes an archive of the files that it has, so what was compared is what is kept
#   no answer      makes a normal archive, which records the failure and is tried again as usual.
#                  The same for a URL that is not only a page any more.
#
# No row exists until the job keeps the files.
class FollowPageJob < CaptureJob
  include GoodJob::ActiveJobExtensions::InterruptErrors

  # GoodJob starts a job again when its worker died, without a limit, and a look has no row that
  # StuckArchivesJob could end. The page can be what killed the worker, so a look never starts twice.
  discard_on(GoodJob::InterruptError) { |job, _error| job.recover }
  # An admin deleted the last archive: the next look compares with the one before it.
  discard_on ActiveJob::DeserializationError

  def perform(follow, last)
    @url = follow.url
    return unless current?(follow, last)

    Dir.mktmpdir("stash-follow-page-") do |workdir|
      trial = Capture.new(method_name: "page", started_at: Time.current, archive: Archive.new(url: @url))
      outputs = capture_page(trial, workdir)
      next archive_as_usual(follow, last) if outputs.nil?

      same = same_text?(outputs, last)
      if same && !weekly_copy_due?(follow, last) then record_no_change(follow, last)
      else keep(follow, last, trial, outputs, reason: { true => "weekly_copy", false => "text_changed" }[same])
      end
    end
  end

  # After the worker died in a look. When the look had made its archive already, the files are gone,
  # so a new attempt captures the page again for it. What the first attempt stored stays under
  # "Earlier runs". Both ways end in jobs that StuckArchivesJob knows.
  def recover
    follow, last = arguments
    @url = follow.url
    archive_as_usual(follow, last)
    follow.with_lock do
      made = follow.newest_archive
      next if made.nil? || made == last

      made.current_captures.where(method_name: "page", status: "running").each do |capture|
        capture.update!(status: "failed", error: "the worker stopped while it stored the files", error_code: "unexpected",
          finished_at: Time.current)
        again = made.captures.create!(method_name: "page", attempt: capture.attempt + 1, position: capture.position)
        CaptureJob.perform_later(again)
        # The new capture is not the one that was compared.
        made.update!(follow_reason: nil)
      end
    end
  end

  private

  # The outputs of the page capturer, or nil when a normal archive must find out what is wrong.
  def capture_page(trial, workdir)
    return if NetworkGuard.private_host?(@url)
    return if Capturers::Router.methods_for(@url, content_type: Capturers::Download.content_type(@url)) != [ "page" ]

    with_egress_proxy(trial) { trial.capturer.new(trial, workdir).call }
  rescue StandardError => e
    Rails.logger.warn("Follow page: #{e.class}: #{e.message.to_s.first(300)}")
    nil
  end

  # Nil when the texts cannot be compared: a copy too many is better than a change that is lost.
  def same_text?(outputs, last)
    text = outputs.find { |output| output.filename == PageText::FILENAME }
    texts = [ text && File.read(text.path), last.page_text&.file&.download ].map { |value| PageText.fingerprint(value) }
    texts.first == texts.last if texts.all?
  rescue StandardError => e
    Rails.logger.warn("Follow page: no text of #{last.public_id}: #{e.class}: #{e.message.to_s.first(300)}")
    nil
  end

  def weekly_copy_due?(follow, last)
    last.created_at <= Follow.copy_every.ago && follow.archives_count < Follow.near_limit
  end

  def record_no_change(follow, last)
    with_current(follow, last) { follow.update!(last_unchanged_at: Time.current) }
  end

  def archive_as_usual(follow, last)
    with_current(follow, last) { Follows::Check.new(follow, Time.current, nil).start_archive(nil) }
  rescue ActiveRecord::RecordInvalid => e
    # The URL cannot be archived any more (the host has a private address now).
    Rails.logger.error("Follow #{follow.public_id}: #{e.message}")
  end

  def keep(follow, last, trial, outputs, reason:)
    capture = with_current(follow, last) do
      archive = Follows::Check.new(follow, Time.current, nil).start_archive(nil, enqueue: false, reason: reason)
      archive.captures.create!(method_name: "page", status: "running", started_at: trial.started_at, log: trial.log)
        .tap { archive.refresh_status! }
    end
    return unless capture

    # After the transaction: Active Storage uploads a file when its row is committed.
    begin
      store(capture, outputs)
      finish(capture, "done")
    rescue StandardError => e
      finish(capture, "failed", error: "#{e.class}: #{e.message.to_s.first(500)}", error_code: "unexpected")
      raise
    end
  end

  # Runs the block on the locked follow. The capture took a while: when the follow stopped, has
  # another archive or another URL by now, the look counts for nothing.
  def with_current(follow, last)
    follow.with_lock { yield if current?(follow, last) }
  end

  def current?(follow, last)
    follow.active? && follow.ends_at.future? && follow.url == @url && follow.newest_archive == last &&
      follow.archives_count < Follow.max_archives && last.reload.finished?
  end
end
