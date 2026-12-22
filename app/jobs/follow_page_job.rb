# The daily look at a followed page (Follows::Check). It captures the page in full, compares its
# visible text with the one of the follow's last archive (PageText.fingerprint), and then:
#
#   the same text  records "no change" on the follow (last_unchanged_at) and keeps no file
#   another text   makes an archive of the files that it has, so what was compared is what is kept
#   no answer      makes a normal archive, which records the failure and is tried again as usual.
#                  The same for a URL that is not only a page any more.
#
# No row exists until the text changed. A job that is lost costs one day: the next look is a day
# after this one.
class FollowPageJob < CaptureJob
  # An admin deleted the last archive: the next look compares with the one before it.
  discard_on ActiveJob::DeserializationError

  def perform(follow, last)
    return unless current?(follow, last)

    Dir.mktmpdir("stash-follow-page-") do |workdir|
      trial = Capture.new(method_name: "page", started_at: Time.current, archive: Archive.new(url: follow.url))
      outputs = capture_page(trial, workdir)
      if outputs.nil? then archive_as_usual(follow, last)
      elsif same_text?(outputs, last) then record_no_change(follow, last)
      else keep(follow, last, trial, outputs)
      end
    end
  end

  private

  # The outputs of the page capturer, or nil when a normal archive must find out what is wrong.
  def capture_page(trial, workdir)
    url = trial.archive.url
    return if NetworkGuard.private_host?(url)
    return if Capturers::Router.methods_for(url, content_type: Capturers::Download.content_type(url)) != [ "page" ]

    with_egress_proxy(trial) { trial.capturer.new(trial, workdir).call }
  rescue StandardError => e
    Rails.logger.warn("Follow page #{url}: #{e.class}: #{e.message.to_s.first(300)}")
    nil
  end

  def same_text?(outputs, last)
    text = outputs.find { |output| output.filename == PageText::FILENAME }
    fingerprint = text && PageText.fingerprint(File.read(text.path))
    fingerprint.present? && fingerprint == PageText.fingerprint(last.page_text&.file&.download)
  rescue ActiveStorage::FileNotFoundError
    false
  end

  def record_no_change(follow, last)
    with_current(follow, last) { follow.update!(last_unchanged_at: Time.current) }
  end

  def archive_as_usual(follow, last)
    with_current(follow, last) { Follows::Check.new(follow, Time.current, nil).start_archive(nil) }
  end

  def keep(follow, last, trial, outputs)
    capture = with_current(follow, last) do
      archive = Follows::Check.new(follow, Time.current, nil).start_archive(nil, enqueue: false)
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

  # Runs the block on the locked follow. The capture took a while: when the follow stopped, or has
  # another archive by now, the look counts for nothing.
  def with_current(follow, last)
    follow.with_lock { yield if current?(follow, last) }
  end

  def current?(follow, last)
    follow.active? && follow.ends_at.future? && follow.newest_archive == last &&
      follow.archives_count < Follow.max_archives && last.reload.finished?
  end
end
