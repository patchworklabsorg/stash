require "test_helper"

class AuditEventsControllerTest < ActionDispatch::IntegrationTest
  def event(reason, action: "archive.deleted", actor: "PWLADA000001", **attributes)
    AuditEvent.create!(action: action, actor_sub: actor, subject_type: "Archive", subject_public_id: "arc_1", reason: reason, **attributes)
  end

  def reasons
    css_select("tbody tr td:nth-child(3)").map { |cell| cell.text.strip.lines.first.strip }
  end

  test "an admin sees the events, newest first, with the details" do
    event("older", created_at: 1.day.ago)
    event("newer", details: { "url" => "https://example.org/<b>gone</b>" })
    sign_in_as(:admin)

    get audit_events_path

    assert_response :success
    assert_equal %w[newer older], reasons
    assert_includes response.body, "https://example.org/&lt;b&gt;gone&lt;/b&gt;"
  end

  test "filters by the action and the actor, together" do
    event("deleted by ada")
    event("stopped by ada", action: "follow.stopped")
    event("deleted by bob", actor: "PWLBOB000001")
    sign_in_as(:admin)

    get audit_events_path(event: "archive.deleted")
    assert_equal [ "deleted by ada", "deleted by bob" ], reasons.sort
    get audit_events_path(actor: "PWLADA000001")
    assert_equal [ "deleted by ada", "stopped by ada" ], reasons.sort
    get audit_events_path(event: "archive.deleted", actor: " PWLADA000001 ")
    assert_equal [ "deleted by ada" ], reasons
    get audit_events_path(event: "archive.unknown")
    assert_includes response.body, "No event matches"
    get audit_events_path(event: [ "x" ], actor: { a: 1 })
    assert_equal 3, reasons.size
  end

  test "goes through the pages without a count" do
    26.times { |i| event("event #{i}", created_at: i.minutes.ago) }
    sign_in_as(:admin)

    get audit_events_path(event: "archive.deleted")
    assert_equal 25, reasons.size
    get css_select("a[rel=next]").first["href"]

    assert_equal [ "event 25" ], reasons
    assert_select "a[rel=prev]", text: "Newer"
    assert_select "a[rel=next]", count: 0
  end

  test "nobody else sees the log" do
    get audit_events_path
    assert_redirected_to sign_in_path

    %i[viewer archivist].each do |role|
      sign_in_as(role)
      get audit_events_path
      assert_response :forbidden
    end
  end

  test "a page past the end says so, and an empty log still says that it is empty" do
    sign_in_as(:admin)

    # Nothing written yet: the first page is empty, not past the end.
    get audit_events_path
    assert_includes response.body, "No events yet"
    assert_not_includes response.body, "Nothing on this page"

    event("only one")
    get audit_events_path(page: 4)
    assert_response :success
    assert_includes response.body, "Nothing on this page"
    assert_not_includes response.body, "No events yet"
  end

  test "a page number too large for the database does not answer 500" do
    event("only one")
    sign_in_as(:admin)

    get audit_events_path(page: "99999999999999999999")

    assert_response :success
  end
end
