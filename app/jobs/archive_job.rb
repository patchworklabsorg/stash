# Plans an archive: asks the server what the URL serves, picks the capture methods, makes the
# capture rows and enqueues one CaptureJob per capture, with its own priority.
#
# An error is tried again, about six minutes in all. After the last attempt the archive fails with
# the reason, so nobody waits for it forever. A rerun that never starts leaves the archive with the
# status of the captures it has: the stored copy is still good.
#
# A rerun gives the next `attempt` number (Archive#start_rerun!). The captures of the earlier
# attempts stay as they are. With `methods` (a rerun of the failed captures), those methods run and
# the server is not asked. In a full rerun, a failed method that no longer applies gets a skipped
# capture, so its old failure no longer counts for the status. A done one stays current: the source
# may be gone, and its files are the copy that matters.
class ArchiveJob < ApplicationJob
  queue_as :captures

  # The priority of a pasted list (ArchiveBatch). GoodJob runs the smallest number first, and a job
  # without a priority has 0, so a list never goes before the submission of a patch app.
  BATCH_PRIORITY = 10

  retry_on StandardError, wait: :polynomially_longer, attempts: 5 do |job, error|
    # A fresh row: the last attempt can leave a change on the job's own copy, which cannot be locked
    # then. Without a copy (the database was down, or the archive is deleted) there is nothing to do.
    archive = job.arguments.first
    archive&.reload&.fail_unfinished!("#{error.class}: #{error.message.to_s.first(500)}")
    raise error # so GoodJob records it
  end

  def perform(archive, attempt: 1, methods: nil)
    return if archive.captures.exists?(attempt: attempt)

    current = archive.captures.latest.to_a
    planned, dropped = methods ? [ methods, [] ] : plan(archive, current)
    positions = current.to_h { |capture| [ capture.method_name, capture.position ] }
    captures = archive.captures.where(attempt: attempt)
    Archive.transaction do
      archive.save!
      planned.each_with_index do |method_name, position|
        # A rerun of some methods keeps their places in the list.
        captures.create!(method_name: method_name, position: methods ? positions.fetch(method_name, position) : position)
      end
      dropped.each.with_index(planned.size) do |method_name, position|
        captures.create!(method_name: method_name, position: position, status: "skipped",
          error: "does not apply to what the URL serves now")
      end
      # GoodJob is in the same database, so the rows and their jobs are saved together.
      captures.where(status: "queued").each { |capture| CaptureJob.set(priority: priority).perform_later(capture) }
    end
  end

  private

  # The methods for what the URL serves now, and the failed ones that no longer apply. Sets the
  # archive's kind, except when a stored copy is of a method that the URL no longer asks for (an
  # error page where a PDF was): the kind stays that of the copy.
  def plan(archive, current)
    content_type = Capturers::Download.content_type(archive.url)
    planned = Capturers::Router.methods_for(archive.url, content_type: content_type)
    others = current.reject { |capture| planned.include?(capture.method_name) }
    kind = Capturers::Router.kind_for(archive.url, content_type: content_type)
    archive.kind = kind if kind != "page" || others.none? { |c| c.status == "done" }
    # With no answer from the server, nothing says that a method no longer applies.
    dropped = content_type ? others.select { |c| c.status == "failed" }.map(&:method_name) : []
    [ planned, dropped ]
  end
end
