require "test_helper"

# The timeline page and the follow buttons on it.
class FollowsControllerTest < ActionDispatch::IntegrationTest
  URL = "https://github.com/someone/project".freeze

  test "a viewer sees the timeline, with the commit links between archives" do
    create_archive(url: URL, revision: "a" * 40, created_at: 2.days.ago)
    create_archive(url: URL, revision: "b" * 40)
    Follow.start!(url: URL, owner: "krater")
    sign_in_as(:viewer)

    get timeline_archives_path(url: URL)

    assert_response :success
    assert_includes response.body, "https://github.com/someone/project/compare/#{"a" * 40}...#{"b" * 40}"
    assert_includes response.body, "krater"
    assert_not_includes response.body, "Follow until"
    assert_not_includes response.body, ">Stop<"
  end

  test "a repository on GitLab gets commit links too, and one on an unknown host gets none" do
    { "https://gitlab.com/group/project" => true, "https://git.example.org/group/project.git" => false }.each do |url, link|
      create_archive(url: url, revision: "a" * 40, created_at: 2.days.ago)
      create_archive(url: url, revision: "b" * 40)
      sign_in_as(:viewer)

      get timeline_archives_path(url: url)

      assert_response :success
      assert_equal link, response.body.include?("https://gitlab.com/group/project/-/compare/#{"a" * 40}...#{"b" * 40}")
      assert_equal link, response.body.include?(">changes<")
    end
  end

  test "the timeline marks a rewritten history, and links the archive that still holds the commit" do
    earlier = create_archive(url: URL, revision: "a" * 40, default_branch: "main", created_at: Time.utc(2026, 12, 1, 9, 30))
    capture = earlier.captures.create!(method_name: "git", status: "done", position: 0, finished_at: 1.day.ago)
    # A copy whose git capture failed after it read the same new commit: not what the check used.
    create_archive(url: URL, revision: "b" * 40, default_branch: "trunk", created_at: 1.hour.ago)
    create_archive(url: URL, revision: "b" * 40, default_branch: "trunk", previous_revision: "a" * 40, history: "rewritten")
    sign_in_as(:viewer)

    get timeline_archives_path(url: URL)

    assert_select ".badge", text: "history rewritten", count: 1
    assert_select "td p", text: /the earlier commit is not in this history\.\s+The archive of Dec 1, 2026, 9:30 AM UTC still holds it\./
    assert_select "td p a[href=?]", archive_path(earlier)
    assert_not_includes response.body, "same as before"
    assert_select "td p", text: /default branch changed\s+from main\s+to trunk/

    capture.update!(status: "failed")
    get timeline_archives_path(url: URL)

    assert_select ".badge", text: "history rewritten", count: 1
    assert_not_includes response.body, "still holds it"
  end

  test "a history that continues has no badge" do
    create_archive(url: URL, revision: "a" * 40, default_branch: "main", created_at: 1.day.ago)
    create_archive(url: URL, revision: "b" * 40, default_branch: "main", previous_revision: "a" * 40, history: "continues")
    sign_in_as(:viewer)

    get timeline_archives_path(url: URL)

    assert_not_includes response.body, "history rewritten"
    assert_not_includes response.body, "default branch changed"
  end

  test "an archivist picks what a follow of a repository watches; a page has no choice" do
    create_archive(url: URL)
    create_archive(url: "https://example.org/project")
    sign_in_as(:archivist)

    get timeline_archives_path(url: "https://example.org/project")
    assert_select "select[name=watch]", count: 0
    get timeline_archives_path(url: URL)
    assert_select "select[name=watch] option", count: 2

    post follows_path, params: { url: URL, ends_on: 30.days.from_now.to_date.iso8601, watch: "all" }
    assert_equal "all", Follow.sole.watch
    follow_redirect!
    assert_includes response.body, "watches every branch and tag"

    Follow.sole.stop!("ended")
    get timeline_archives_path(url: URL)
    assert_select "select[name=watch] option[selected]", text: "any branch or tag changes"
  end

  test "the timeline says when a follow cannot watch every branch and tag" do
    follow, = Follow.start!(url: URL, owner: "krater", watch: "all")
    sign_in_as(:viewer)
    note = "cannot watch every branch and tag"
    shown = lambda do |**attributes|
      follow.update!(**attributes)
      get timeline_archives_path(url: URL)
      assert_response :success
      response.body.include?(note)
    end

    assert_not shown.call(last_checked_at: nil), "no look yet"
    assert shown.call(last_checked_at: Time.current), "a look, and no fingerprint"
    assert_not_includes response.body, "watches every branch and tag"
    assert_not shown.call(fingerprint_read_at: 1.hour.ago), "one look without an answer"
    assert_includes response.body, "watches every branch and tag"
    assert shown.call(fingerprint_read_at: 25.hours.ago)
    assert_not shown.call(watch: "default")
    assert_not shown.call(watch: "all", stopped_at: Time.current, stop_reason: "requested")
  end

  test "a restart and a change of watch forget the looks before them" do
    read = { last_checked_at: 2.days.ago, fingerprint_read_at: 2.days.ago }
    follow, = Follow.start!(url: URL, owner: "krater", watch: "all")
    follow.update!(**read)
    Follow.start!(url: URL, owner: "krater")
    assert_predicate follow.reload, :refs_unreadable?, "a renewal keeps them"

    follow.stop!("requested")
    Follow.start!(url: URL, owner: "krater")
    assert_not_predicate follow.reload, :refs_unreadable?, "no look since the restart"

    # A look at the default branch worked, and the refs cannot be read.
    follow.update!(watch: "default", last_checked_at: 1.minute.ago, fingerprint_read_at: 1.minute.ago)
    Follow.start!(url: URL, owner: "krater", watch: "all")
    Follows::Check.call(follow.reload, fingerprint: nil)
    assert_predicate follow.reload, :refs_unreadable?

    # A follow that stays stopped keeps its last look: there is no next one.
    follow.stop!("archive_limit")
    Follow.start!(url: URL, owner: "krater", watch: "default")
    assert_not_nil follow.reload.last_checked_at
  end

  test "a URL with no archive has no timeline" do
    sign_in_as(:viewer)

    get timeline_archives_path(url: "https://example.org/none")

    assert_response :not_found
  end

  test "signed out goes to sign-in" do
    get timeline_archives_path(url: URL)

    assert_redirected_to sign_in_path
  end

  test "a viewer cannot start or stop a follow" do
    follow, = Follow.start!(url: URL, owner: Follow::STASH_OWNER)
    sign_in_as(:viewer)

    post follows_path, params: { url: URL }
    assert_response :forbidden
    delete follow_path(follow)
    assert_response :forbidden
    assert follow.reload.active?
  end

  test "an archivist follows a URL until a day, and stops it" do
    create_archive(url: URL)
    sign_in_as(:archivist, sub: "PWLARCHIV001")

    post follows_path, params: { url: URL, ends_on: 30.days.from_now.to_date.iso8601 }

    follow = Follow.find_by!(owner: Follow::STASH_OWNER)
    assert_redirected_to timeline_archives_path(url: URL)
    assert_equal "PWLARCHIV001", follow.requested_by_sub
    assert_equal 30.days.from_now.to_date, follow.ends_at.to_date

    delete follow_path(follow)
    assert_equal "requested", follow.reload.stop_reason
  end

  test "a follow ends at the end of the picked day in the zone of the reader, and shows that day" do
    create_archive(url: URL)
    # 11:30 PM on December 30 in New York. In UTC it is December 31 already.
    travel_to Time.utc(2026, 12, 31, 4, 30) do
      sign_in_as(:archivist)
      cookies[:tz] = "America/New_York"
      get timeline_archives_path(url: URL)
      assert_select "input[name=ends_on][min='2026-12-31'][value='2027-03-30'][max='2027-12-29']", count: 1

      post follows_path, params: { url: URL, ends_on: "2026-12-31" }
      assert_equal Time.utc(2027, 1, 1, 4, 59, 59), Follow.sole.ends_at.change(usec: 0)

      assert_equal "Following #{URL} until Dec 31, 2026, 11:59 PM EST (Jan 1, 2027, 04:59 UTC).", flash[:notice]
      follow_redirect!
      assert_select ".record-meta time[datetime='2027-01-01T04:59:59Z']", text: "Dec 31, 2026"
    end
  end

  test "Stop asks before it stops, for a follow of Stash and of an app" do
    Follow.start!(url: URL, owner: Follow::STASH_OWNER)
    Follow.start!(url: URL, owner: "krater")
    sign_in_as(:admin)

    get timeline_archives_path(url: URL)

    assert_select "form.record-actions[data-turbo-confirm^='Stop this follow?']", count: 2
  end

  test "a follow from the archive page goes back to that page, and never to another site" do
    archive = create_archive(url: URL)
    sign_in_as(:archivist)
    params = { url: URL, ends_on: 30.days.from_now.to_date.iso8601 }

    post follows_path, params: params, headers: { "Referer" => archive_url(archive) }
    assert_redirected_to archive_path(archive)

    post follows_path, params: params, headers: { "Referer" => "https://example.org/" }
    assert_redirected_to timeline_archives_path(url: URL)
  end

  test "the last day the form offers is accepted, and a form with no day is refused" do
    create_archive(url: URL)
    sign_in_as(:archivist)

    post follows_path, params: { url: URL, ends_on: (Date.current + Follow.max_length).iso8601 }
    assert Follow.find_by(owner: Follow::STASH_OWNER)&.active?, flash[:alert]

    Follow.delete_all
    post follows_path, params: { url: URL, ends_on: "soon" }
    assert_equal "Pick the day the follow ends.", flash[:alert]
    assert_equal 0, Follow.count
  end

  test "a follow at the archive limit stays stopped, and the archivist is told" do
    create_archive(url: URL)
    follow, = Follow.start!(url: URL, owner: Follow::STASH_OWNER)
    follow.stop!("archive_limit")
    sign_in_as(:archivist)

    post follows_path, params: { url: URL, ends_on: 30.days.from_now.to_date.iso8601 }

    assert_match(/stays stopped/, flash[:alert])
    assert_not follow.reload.active?
  end

  test "the timeline says why a page follow kept each copy" do
    url = "https://example.org/story"
    follow, = Follow.start!(url: url, owner: "krater")
    [ nil, "text_changed", "weekly_copy" ].each_with_index do |reason, day|
      create_archive(url: url, follow: follow, follow_reason: reason, created_at: (20 - day).days.ago)
    end
    sign_in_as(:viewer)

    get timeline_archives_path(url: url)

    assert_equal [ "follow weekly copy", "follow text changed", "follow" ], css_select("tbody tr td:nth-child(4)").map { |cell| cell.text.squish }
  end

  test "a follow with no archive yet has a timeline" do
    Follow.start!(url: URL, owner: "krater")
    sign_in_as(:viewer)

    get timeline_archives_path(url: URL)

    assert_response :success
    assert_includes response.body, "The follow makes its first one at its next look"
  end

  test "a follow that stopped before its first archive promises no next look" do
    follow, = Follow.start!(url: URL, owner: "krater")
    follow.stop!("requested")
    sign_in_as(:viewer)

    get timeline_archives_path(url: URL)

    assert_includes response.body, "No archive yet"
    assert_not_includes response.body, "next look"
  end

  test "an archivist cannot stop an app's follow" do
    follow, = Follow.start!(url: URL, owner: "krater")
    sign_in_as(:archivist)

    delete follow_path(follow)

    assert_response :forbidden
    assert follow.reload.active?
  end

  test "an admin stops an app's follow with a reason, and it is audited" do
    follow, = Follow.start!(url: URL, owner: "krater")
    sign_in_as(:admin)

    delete follow_path(follow)
    assert follow.reload.active?, "no reason, no stop"

    assert_difference -> { AuditEvent.count } do
      delete follow_path(follow), params: { reason: "project moved" }
    end
    assert_equal "requested", follow.reload.stop_reason
    assert_equal "follow.stopped", AuditEvent.last.action
  end
end
