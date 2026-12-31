require "digest"

# Runs one capture: makes a work directory, runs the capturer, stores its outputs as artifacts,
# and updates the capture and the archive. The work directory is always deleted.
#
# A capture that raises Capturers::Skip becomes skipped, or failed when an earlier run of the method
# is done (the source is gone). Any other Capturers::Error becomes
# failed with the message in `error`, and keeps the files that the error carries. An unexpected exception also fails the capture, and is
# raised again so GoodJob records it.
#
# When the worker dies during a capture, GoodJob runs the job again on the next worker, and the
# capture starts over. There is no limit on that, so StuckArchivesJob ends a capture that kills
# its worker each time.
class CaptureJob < ApplicationJob
  # A large Hugging Face repository can take an hour. It has one thread of its own, so it never holds
  # the others, and two of them never fill the disk together.
  HUGGING_FACE_QUEUE = "huggingface".freeze
  QUEUES = [ "captures", HUGGING_FACE_QUEUE ].freeze
  queue_as do
    # FollowPageJob takes a follow, not a capture.
    subject = arguments.first
    subject.is_a?(Capture) && subject.method_name == "huggingface" ? HUGGING_FACE_QUEUE : "captures"
  end

  def perform(capture)
    return if capture.finished?

    capture.update!(status: "running", started_at: Time.current, error: nil, error_code: nil)
    # Checked again here, not only when the archive was made: a DNS answer can change.
    if NetworkGuard.private_host?(capture.archive.url)
      raise Capturers::PrivateAddress, "#{capture.archive.host} resolves to a private or internal address"
    end
    Dir.mktmpdir("stash-#{capture.method_name}-") do |workdir|
      capturer = capture.capturer.new(capture, workdir)
      begin
        outputs = with_egress_proxy(capture) { capturer.call }
      rescue Capturers::Error => e
        store(capture, e.outputs) if e.outputs
        raise
      end
      store(capture, outputs)
      # Only now: a capture that fails in a rerun leaves the facts of the copy that is stored.
      capture.archive.update_columns(capturer.archive_facts) if capturer.archive_facts
    end
    finish(capture, "done")
    Sources::Check.captured(capture)
  rescue Capturers::Skip => e
    # The method worked in an earlier run, so it does apply: what it kept is gone from the URL.
    if capture.archive.captures.exists?(method_name: capture.method_name, status: "done")
      finish(capture, "failed", error: "NotFound: #{e.message}", error_code: "not_found")
    else
      finish(capture, "skipped", error: e.message)
    end
  rescue Capturers::Error => e
    finish(capture, "failed", error: "#{e.class.name.demodulize}: #{e.message}", error_code: e.code)
  rescue StandardError => e
    finish(capture, "failed", error: "#{e.class}: #{e.message.to_s.first(500)}", error_code: "unexpected")
    raise
  end

  private

  # Runs the capturer with its own egress proxy, so the hosts the proxy refused belong to this
  # capture. A tool reports a refusal as a plain failure (a 403, a tunnel that failed), so a
  # failure after a refusal becomes PrivateAddress, unless the error has an HTTP status that the proxy
  # does not give for a refusal: then the site itself answered. A capture that still finished keeps a line
  # in its log for each refused host: a page can link to a private address and still capture.
  def with_egress_proxy(capture)
    Capturers::EgressProxy.open do |proxy|
      yield
    rescue Capturers::Skip, Capturers::PrivateAddress
      raise
    rescue Capturers::Error => e
      raise e if proxy.refusals.empty? || (e.http_status && e.http_status != 403)

      refused = Capturers::PrivateAddress.new("#{proxy.refusals.first} (the capture failed after this: #{e.message})")
      refused.outputs = e.outputs
      raise refused
    ensure
      proxy.refusals.each { |line| capture.log!("egress proxy refused #{line}") }
    end
  end

  def store(capture, outputs)
    outputs.each do |out|
      next store_shared(capture, out) if out.blob

      sha = Digest::SHA256.file(out.path).hexdigest
      artifact = capture.artifacts.build(role: out.role, filename: out.filename, content_type: out.content_type,
        byte_size: File.size(out.path), sha256: sha)
      artifact.file.attach(io: File.open(out.path, "rb"), filename: out.filename, content_type: out.content_type,
        identify: false)
      artifact.save!
      capture.log!("stored #{out.role} #{out.filename} (#{artifact.byte_size} bytes, sha256 #{sha.first(12)})")
    end
  end

  # An artifact for a file that storage has already. Active Storage deletes a blob only when its last
  # attachment is gone, so each artifact can be deleted by itself.
  def store_shared(capture, out)
    artifact = capture.artifacts.build(role: out.role, filename: out.filename, content_type: out.content_type,
      byte_size: out.blob.byte_size, sha256: out.sha256)
    artifact.file.attach(out.blob)
    artifact.save!
    capture.log!("kept #{out.role} #{out.filename} (#{artifact.byte_size} bytes, sha256 #{artifact.sha256.first(12)})")
  end

  def finish(capture, status, error: nil, error_code: nil)
    # An error class that is not in CODES (a bare Capturers::Error, a new subclass) must not
    # leave the capture running on a validation error.
    error_code = "unexpected" if error_code && Capturers::CODES.exclude?(error_code)
    # StuckArchivesJob can have failed the capture in the meantime. Its reason must not stay.
    capture.error_will_change!
    capture.error_code_will_change!
    capture.update!(status: status, error: error, error_code: error_code, finished_at: Time.current)
    capture.archive.capture_page_instead!(priority: priority) if status == "skipped"
    capture.archive.refresh_status!
  end
end
