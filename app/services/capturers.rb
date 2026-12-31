# Capturers: one class per capture method, in app/services/capturers/. Each takes a Capture and a
# work directory, writes files into that directory, and returns the artifacts to store.
# CaptureJob runs them. Capturers::Router picks them from a URL.
#
# Every external tool runs through Capturers::Subprocess: a clean environment, the URL as an
# argument (never a shell string), a timeout and an output cap. A capturer never runs code from
# the archived content.
module Capturers
  # A capture that cannot finish raises one of these. The class is the reason, in a form a
  # patch app can act on: `code` goes into `captures.error_code` and into the API, the message
  # into `captures.error`. Capturers.hint(code) is the sentence for the person who can fix it.
  class Error < StandardError
    # The HTTP status that caused it, when one did.
    attr_accessor :http_status
    # The output of the tool that failed, when one did (Base#run!).
    attr_accessor :tool_output
    # The exit status of that tool, or nil when a signal ended it.
    attr_accessor :tool_status
    # The files that the capturer wrote all the same, a list of Outputs. CaptureJob stores them on
    # the failed capture (Page: the error page).
    attr_accessor :outputs

    def self.code
      name.demodulize.underscore
    end

    def code
      self.class.code
    end
  end

  # The method does not apply to this URL after all. The capture becomes `skipped`.
  class Skip < Error; end
  # The tool ran past CAPTURE_TIMEOUT.
  class Timeout < Error; end
  # The output passed CAPTURE_MAX_BYTES.
  class TooLarge < Error; end
  # The tool exited with an error, and nothing more specific is known.
  class ToolFailed < Error; end
  # The source needs a sign-in or a share: a private repository, a Google document that is not
  # shared with anyone with the link, a private video. The owner can fix it.
  class NotPublic < Error; end
  # Nothing is at the URL: 404 or 410, a deleted video, a repository that is gone.
  class NotFound < Error; end
  # The host refused the archiver: 403, 429, an anti-bot wall. Later may work.
  class Blocked < Error; end
  # The URL, or a redirect from it, points to a private or internal address (NetworkGuard).
  # Stash archives the public internet only.
  class PrivateAddress < Error; end

  # The error codes a capture can carry, in the order that matters most to the person who
  # submitted the URL. Archive#problem picks the first one present.
  CODES = %w[not_public not_found private_address blocked too_large timeout tool_failed unexpected].freeze

  HINTS = {
    "not_public" => "The source is private. Ask the owner to share it with anyone with the link, or to send a public URL, then run the archive again.",
    "not_found" => "Nothing is at that URL. Ask for the right link, then run the archive again.",
    "private_address" => "The URL points to a private or internal network address. Stash archives public sources only. Send a public URL.",
    "blocked" => "The site refused the archiver. Run the archive again later.",
    "too_large" => "The file is larger than the size limit.",
    "timeout" => "The capture ran out of time. Run the archive again.",
    "tool_failed" => "The site answered with an error, or the capture tool failed. Check that the URL works, then run the archive again. If it works and the archive still fails, it is a Stash problem.",
    "unexpected" => "Stash hit an unexpected error. Run the archive again. If it fails the same way, it is a Stash problem."
  }.freeze

  # With GITHUB_TOKEN set, a private GitHub repository can be archived once pwlbot can read it.
  GITHUB_NOT_PUBLIC_HINT = "The source is private. Ask the owner to share it with anyone with the link " \
                           "(for a GitHub repository: invite #{GithubToken::BOT} with read access), " \
                           "or to send a public URL, then run the archive again.".freeze

  # One sentence for a person, for a code. Unknown codes get the generic one.
  def self.hint(code)
    return GITHUB_NOT_PUBLIC_HINT if code.to_s == "not_public" && GithubToken.value

    HINTS.fetch(code.to_s, HINTS["tool_failed"])
  end

  # Builds the error for an HTTP status: 401 needs a sign-in, 403 and 429 are a refusal, 404 and
  # 410 mean gone, anything else is a plain failure.
  def self.http_error(status, message)
    klass =
      case status.to_i
      when 401 then NotPublic
      when 403, 429 then Blocked
      when 404, 410 then NotFound
      else ToolFailed
      end
    error = klass.new(message)
    error.http_status = status.to_i
    error
  end

  # One file for CaptureJob to store. `path` is inside the work directory. A file that storage has
  # already comes with its `blob` and its `sha256` in place of a path.
  Output = Data.define(:role, :path, :filename, :content_type, :blob, :sha256) do
    def initialize(blob: nil, sha256: nil, **) = super
  end

  # Limits, read from the environment each time so tests can change them.
  def self.timeout
    ENV.fetch("CAPTURE_TIMEOUT", 600).to_i.seconds
  end

  def self.max_bytes
    ENV.fetch("CAPTURE_MAX_BYTES", 2.gigabytes).to_i
  end

  # The limits of Capturers::HuggingFace, for all the files of a repository together.
  def self.hugging_face_timeout
    ENV.fetch("HUGGINGFACE_TIMEOUT", 3600).to_i.seconds
  end

  def self.hugging_face_max_bytes
    ENV.fetch("HUGGINGFACE_MAX_BYTES", 10.gigabytes).to_i
  end
end
