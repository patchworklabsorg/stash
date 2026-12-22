require "test_helper"
require "support/event_endpoints"

# Which changes make an event, and for whom.
class EventsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include EventEndpoints

  URL = "https://example.org/project".freeze

  def running_archive(client_id: "krater", **attributes)
    archive = create_archive(url: URL, client_id: client_id, **attributes)
    archive.captures.create!(method_name: "page", status: "done", position: 0)
    archive.captures.create!(method_name: "git", status: "running", position: 1)
    archive.refresh_status!
    archive
  end

  def fail_capture(archive)
    archive.captures.find_by!(method_name: "git").update!(status: "failed", error_code: "not_public", error: "NotPublic: https://secret.example")
  end

  test "an archive that finishes sends one event, with ids and states only" do
    with_event_endpoint do
      archive = running_archive(note: "a note", reference: { "submission" => "sub_1" })
      assert_equal 0, EventDelivery.count

      fail_capture(archive)
      assert_enqueued_jobs(1, only: EventDeliveryJob) { 2.times { archive.refresh_status! } }

      delivery = EventDelivery.sole
      body = JSON.parse(delivery.body)
      assert_equal [ "krater", "archive.finished" ], [ delivery.client_id, delivery.event ]
      assert_equal %w[id type created_at data], body.keys
      assert_match(/\Aevt_/, body["id"])
      assert_equal({ "archive" => archive.public_id, "status" => "partial", "problem" => "not_public", "follow" => nil }, body["data"])
    end
  end

  test "the last two captures that end at the same time send one event" do
    with_event_endpoint do
      archive = running_archive
      # Both jobs loaded the archive while it was running.
      first, second = Archive.find(archive.id), Archive.find(archive.id)
      fail_capture(archive)

      [ first, second ].each(&:refresh_status!)

      assert_equal 1, EventDelivery.count
      assert_equal "partial", second.status
    end
  end

  test "an archive that runs again and finishes again sends a second event" do
    with_event_endpoint do
      archive = running_archive
      fail_capture(archive)
      archive.refresh_status!
      run = archive.start_rerun!(failed_only: true)
      git = archive.captures.create!(method_name: "git", status: "running", position: 1, attempt: run[:attempt])
      archive.refresh_status!
      assert_equal 1, EventDelivery.count
      git.update!(status: "done")
      archive.refresh_status!

      assert_equal 2, EventDelivery.count
      # The status and the problem of the newest attempt, not of the failed one before it.
      assert_equal [ "done", nil ], EventDelivery.order(:created_at).last.data.values_at("status", "problem")
    end
  end

  test "an archive that is deleted while a capture runs is left alone" do
    archive = running_archive
    Archive.find(archive.id).destroy!

    assert_nil archive.refresh_status!
  end

  test "a follow tells its owner about each new archive, and once that it stopped" do
    with_event_endpoint do
      follow, = Follow.start!(url: URL, owner: "krater")
      archive = Follows::Check.call(follow)
      stale = Follow.find(follow.id)
      follow.stop!("requested")
      stale.stop!("ended")

      archived, stopped = EventDelivery.order(:created_at).to_a.map { |d| [ d.client_id, d.event, d.data ] }
      assert_equal [ "krater", "follow.archived", { "follow" => follow.public_id, "archive" => archive.public_id } ], archived
      assert_equal [ "krater", "follow.stopped", { "follow" => follow.public_id, "state" => "stopped", "stop_reason" => "requested" } ], stopped
      assert_equal 2, EventDelivery.count
      assert_equal "requested", stale.stop_reason
    end
  end

  # An archive of a follow whose git capture found a rewrite, and whose page capture failed.
  def rewritten_archive(follow, history: "rewritten")
    archive = create_archive(url: URL, client_id: "krater", follow: follow)
    archive.captures.create!(method_name: "git", status: "done", position: 0)
    archive.captures.create!(method_name: "page", status: "running", position: 1)
    archive.update!(history: history, previous_revision: "a" * 40)
    archive.refresh_status!
    archive
  end

  test "a follow tells its owner once that the history was rewritten, when the archive finishes" do
    with_event_endpoint do
      follow, = Follow.start!(url: URL, owner: "krater")
      archive = rewritten_archive(follow)
      assert_equal 0, EventDelivery.count

      archive.captures.find_by!(method_name: "page").update!(status: "failed", error_code: "timeout")
      2.times { archive.refresh_status! }

      assert_equal %w[archive.finished follow.history_rewritten], EventDelivery.pluck(:event).sort
      assert_equal({ "follow" => follow.public_id, "archive" => archive.public_id },
        EventDelivery.find_by!(event: "follow.history_rewritten").data)

      # A rerun of the failed page capture finds no new rewrite.
      run = archive.start_rerun!(failed_only: true)
      archive.captures.create!(method_name: "page", status: "done", position: 1, attempt: run[:attempt])
      archive.refresh_status!
      assert_equal %w[archive.finished archive.finished follow.history_rewritten], EventDelivery.pluck(:event).sort
    end
  end

  test "a history that continues, and a rewrite outside a follow, send no rewrite event" do
    with_event_endpoint do
      follow, = Follow.start!(url: URL, owner: "krater")
      [ rewritten_archive(follow, history: "continues"), rewritten_archive(nil) ].each do |archive|
        archive.captures.find_by!(method_name: "page").update!(status: "done")
        archive.refresh_status!
      end

      assert_equal %w[archive.finished archive.finished], EventDelivery.pluck(:event)
    end
  end

  test "a follow whose end time passed says ended" do
    with_event_endpoint do
      follow, = Follow.start!(url: URL, owner: "krater")
      Follows::Check.call(follow, now: follow.ends_at + 1)

      assert_equal "ended", EventDelivery.sole.data["state"]
    end
  end

  test "an app without an endpoint, a person and an archivist's follow send nothing" do
    with_event_endpoint do
      [ "someone-else", "unknown", nil ].each do |client_id|
        archive = running_archive(client_id: client_id)
        fail_capture(archive)
        archive.refresh_status!
        assert archive.finished?
      end
      follow, = Follow.start!(url: URL, owner: Follow::STASH_OWNER)
      Follows::Check.call(follow)
      follow.stop!("requested")
    end
    follow, = Follow.start!(url: URL, owner: "krater")
    follow.stop!("requested")

    assert_equal 0, EventDelivery.count
    assert_no_enqueued_jobs only: EventDeliveryJob
  end

  test "a change that rolls back sends nothing" do
    with_event_endpoint do
      follow, = Follow.start!(url: URL, owner: "krater")
      Follow.transaction(requires_new: true) do
        follow.stop!("requested")
        raise ActiveRecord::Rollback
      end

      assert_equal 0, EventDelivery.count
    end
  end
end
