# Tells a patch app when something changed, so that it does not have to poll. See docs/api.md,
# "Events", for the contract.
#
#   archive.finished  an archive has all its captures: done, partial or failed
#   follow.archived   a follow started a new archive
#   follow.history_rewritten  an archive of a follow finished, and the default branch no longer
#                     has the commit of the archive before it (Archive::HISTORIES)
#   follow.stopped    a follow stopped, or its end time passed
#
# The events of an archive or a follow go to the patch app that owns it (the client_id), and only
# when the environment configures an endpoint for that client_id (Events::Endpoints). A request
# can never name an endpoint. The body holds ids and states only: no URL and no member data.
#
# Call these inside the transaction that makes the change. The delivery row and its job are
# written in that same transaction (GoodJob is in the same database), so a change that rolls
# back sends nothing, and a change that commits is always sent.
module Events
  module_function

  def archive_finished(archive)
    record(archive.client_id, "archive.finished") do
      { archive: archive.public_id, status: archive.status, problem: archive.problem&.fetch(:code), follow: archive.follow&.public_id }
    end
  end

  def follow_archived(follow, archive)
    record(follow.owner, "follow.archived") { { follow: follow.public_id, archive: archive.public_id } }
  end

  def follow_history_rewritten(archive)
    follow = archive.follow
    record(follow.owner, "follow.history_rewritten") { { follow: follow.public_id, archive: archive.public_id } }
  end

  def follow_stopped(follow)
    record(follow.owner, "follow.stopped") do
      { follow: follow.public_id, state: follow.state, stop_reason: follow.stop_reason }
    end
  end

  # The block gives the data. It runs only when the app has an endpoint.
  def record(client_id, event)
    return nil unless Endpoints.for(client_id)

    EventDelivery.transaction do
      delivery = EventDelivery.build_for(client_id: client_id, event: event, data: yield)
      delivery.save!
      EventDeliveryJob.perform_later(delivery)
      delivery
    end
  end
  private_class_method :record
end
