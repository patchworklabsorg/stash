require "test_helper"

class ArchivesControllerTest < ActionDispatch::IntegrationTest
  REPO = "https://github.com/someone/project".freeze

  test "signed out goes to sign-in" do
    get archives_path

    assert_redirected_to sign_in_path
  end

  test "a person with no role gets 403 and no session" do
    sign_in_as

    assert_response :forbidden
    get archives_path
    assert_redirected_to sign_in_path
  end

  test "a viewer sees the list and an archive" do
    archive = create_archive_with_captures({ "page" => "done" })
    sign_in_as(:viewer)

    get archives_path
    assert_response :success
    assert_includes response.body, archive.url

    get archive_path(archive)
    assert_response :success
    assert_includes response.body, archive.public_id
    assert_not_includes response.body, "Delete this archive"
    # Finished: nothing polls. The morph metas stay, so the last refresh of a running page morphs too.
    assert_select "[data-controller=poll]", count: 0
    assert_select "meta[name=turbo-refresh-method][content=morph]", count: 1
  end

  test "an archive that is still running polls for its result and morphs the page" do
    archive = create_archive_with_captures({ "page" => "running", "git" => "queued" })
    sign_in_as(:viewer)

    get archive_path(archive)

    assert_response :success
    assert_select "[data-controller=poll][data-poll-interval-value='5000']", count: 1
    assert_select "meta[name=turbo-refresh-method][content=morph]", count: 1
    assert_select "meta[name=turbo-refresh-scroll][content=preserve]", count: 1
    assert_includes response.body, "This page updates itself as they finish"
  end

  test "an archive that a lost job ended does not poll, and says why" do
    planned = create_archive_with_captures({ "document" => "running" })
    unplanned = create_archive(url: "https://example.org/unplanned")
    skipped = create_archive_with_captures({ "document" => "skipped", "page" => "skipped" }, url: "https://example.org/skipped")
    [ planned, unplanned ].each { |archive| archive.fail_unfinished!("the job was lost") }
    sign_in_as(:viewer)

    [ planned, unplanned, skipped ].each do |archive|
      get archive_path(archive)

      assert_response :success
      assert_select "[data-controller=poll]", count: 0
      assert_includes response.body, "the job was lost" unless archive == skipped
    end
  end

  test "the list searches by URL, host and note" do
    create_archive(url: "https://example.org/alpha", note: "first")
    create_archive(url: "https://other.test/beta", note: "second")
    sign_in_as(:viewer)

    get archives_path(q: "other.test")
    assert_includes response.body, "https://other.test/beta"
    assert_not_includes response.body, "https://example.org/alpha"

    get archives_path(q: "first")
    assert_includes response.body, "https://example.org/alpha"
  end

  test "the list searches the values of the reference" do
    create_archive(url: "https://example.org/alpha", reference: { "project" => "prj_k3x9", "team" => "PWL5A1B2C3D4 PWL9Z8Y7X6W5" })
    create_archive(url: "https://other.test/beta", reference: { "project" => "prj_zzzz" })
    sign_in_as(:viewer)

    get archives_path(q: "prj_k3x9")
    assert_includes response.body, "https://example.org/alpha"
    assert_not_includes response.body, "https://other.test/beta"

    get archives_path(q: "PWL9Z8Y7X6W5")
    assert_includes response.body, "https://example.org/alpha"
    assert_not_includes response.body, "https://other.test/beta"

    get archives_path(q: "nothing-like-this")
    assert_not_includes response.body, "https://example.org/alpha"
    assert_not_includes response.body, "https://other.test/beta"

    get archives_path(q: "project")
    assert_not_includes response.body, "https://example.org/alpha"
  end

  test "the list filters, counts the results and keeps the filters in the form" do
    create_archive(url: "https://example.org/alpha", client_id: "app-one")
    create_archive(url: "https://github.com/a/b", client_id: "app-one", reference: { "project" => "prj_1" })
    create_archive(url: "https://github.com/a/c", client_id: "app-two")
    sign_in_as(:viewer)

    get archives_path
    assert_select "p", text: "3 archives"
    assert_select "details[open]", count: 0

    get archives_path(kind: "repo", app: "app-one", reference: { project: "prj_1" }, from: "2020-01-01")
    assert_select "p", text: "1 archive"
    assert_select "td a", text: "https://github.com/a/b", count: 1
    assert_select "details[open]", count: 1
    assert_select "select[name=kind] option[selected][value=repo]", count: 1
    assert_select "select[name=app] option[selected][value=app-one]", count: 1
    assert_select "input[name='reference[project]'][value=prj_1]", count: 1
    assert_select "input[type=date][name=from][value='2020-01-01']", count: 1
  end

  test "the pages of a filtered list keep the filter" do
    26.times { |i| create_archive(url: "https://github.com/a/r#{i}") }
    sign_in_as(:viewer)

    get archives_path(kind: "repo")

    assert_select "a[href='/archives?kind=repo&page=2']"
  end

  test "a page number too large for the database does not answer 500" do
    create_archive
    sign_in_as(:viewer)

    get archives_path(page: "99999999999999999999")

    assert_response :success
  end

  test "a page past the end says so, and offers the first page, with the filter kept" do
    create_archive(url: "https://github.com/a/r")
    sign_in_as(:viewer)

    get archives_path(kind: "repo", page: 5)

    assert_response :success
    assert_not_includes response.body, "Nothing is archived yet"
    assert_includes response.body, "Nothing on this page"
    assert_select "a[href='?kind=repo']", text: "First page"
  end

  test "a filter value that is not valid shows an error and no archive" do
    archive = create_archive
    sign_in_as(:viewer)

    get archives_path(status: "nope")

    assert_response :success
    assert_select "[role=alert]", text: /Change or clear: status/
    assert_not_includes response.body, archive.url
  end

  test "the list shows the problem code of a failed archive" do
    archive = create_archive_with_captures({ "git" => "failed", "page" => "done" })
    archive.captures.find_by(method_name: "git").update!(error_code: "blocked")
    sign_in_as(:viewer)

    get archives_path

    assert_select "td .table-sub", text: "blocked", count: 1
  end

  test "a viewer cannot archive a URL" do
    sign_in_as(:viewer)

    get new_archive_path
    assert_response :forbidden

    assert_no_difference("Archive.count") do
      post archives_path, params: { archive: { url: "https://example.org/" } }
    end
    assert_response :forbidden
  end

  test "a link fills the form and archives nothing" do
    url = "https://example.org/a?b=1&c=<d>"
    get new_archive_path(url: url)
    assert_redirected_to sign_in_path

    sign_in_as(:archivist)
    assert_no_difference("Archive.count") do
      assert_no_enqueued_jobs { get new_archive_path(url: url, note: "for the review") }
    end

    assert_response :success
    assert_select "textarea[name='archive[url]']" do |fields|
      assert_equal url, fields.sole.text.strip
    end
    assert_select "textarea[name='archive[note]']", text: "for the review"
  end

  test "a viewer gets 403 for a link that fills the form" do
    sign_in_as(:viewer)

    get new_archive_path(url: "https://example.org/")

    assert_response :forbidden
  end

  test "an archivist archives a URL and the job is enqueued" do
    sign_in_as(:archivist, sub: "PWLARCHIV001")

    assert_enqueued_with(job: ArchiveJob) do
      post archives_path, params: { archive: { url: "https://example.org/project", note: "a note" } }
    end

    archive = Archive.sole
    assert_redirected_to archive_path(archive)
    assert_equal "PWLARCHIV001", archive.requested_by_sub
    assert_equal "a note", archive.note
    assert_nil archive.client_id
  end

  test "the form offers a follow for a repository only" do
    sign_in_as(:archivist)

    get new_archive_path(url: REPO)
    assert_select "turbo-frame#follow_offer input[type=checkbox][name='archive[follow]']:not([checked])", count: 1
    assert_select "turbo-frame#follow_offer input[type=date][name='archive[follow_until]']" do |fields|
      assert_equal (Date.current + Follow.default_length).iso8601, fields.sole["value"]
    end

    [ {}, { url: "https://example.org/" } ].each do |link|
      get new_archive_path(link)
      assert_select "turbo-frame#follow_offer", count: 1
      assert_select "turbo-frame#follow_offer *", count: 0
    end
  end

  test "an active follow of Stash gets a later end day, and one past its end starts again" do
    follow, = Follow.start!(url: REPO, owner: Follow::STASH_OWNER, ends_at: 1.day.from_now)
    sign_in_as(:archivist)

    [ 20, 30 ].each do |days|
      post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: days.days.from_now.to_date.iso8601 } }
      assert_equal days.days.from_now.to_date, follow.reload.ends_at.to_date
      follow.update_columns(ends_at: 1.minute.ago)
    end

    # Nothing says that Stash follows the URL, before the next look stops the follow.
    get new_archive_path(url: REPO)
    assert_select "input[name='archive[follow]']", count: 1
    get archive_path(Archive.first)
    assert_select "form[action='#{follows_path}']", count: 1
    get archives_path
    assert_select "tbody .badge", text: "followed", count: 0
  end

  test "an active follow of Stash keeps its end day" do
    follow, = Follow.start!(url: REPO, owner: Follow::STASH_OWNER, ends_at: 300.days.from_now, requested_by_sub: "PWLFIRST0001")
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: 10.days.from_now.to_date.iso8601 } }

    assert_redirected_to archive_path(Archive.sole)
    assert_in_delta 300.days.from_now, follow.reload.ends_at, 60
    assert_equal "PWLFIRST0001", follow.requested_by_sub
  end

  test "a follow that cannot start keeps the archive, and the archivist is told" do
    sign_in_as(:archivist)
    looks = 0

    # The host resolves to a private address from the second look on: the one of the follow.
    stub_method(NetworkGuard, :private_host?, ->(_url) { (looks += 1) > 1 }) do
      post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: 10.days.from_now.to_date.iso8601 } }
    end

    assert_redirected_to archive_path(Archive.sole)
    assert_match(/Could not follow: Url points to a private/, flash[:alert])
    assert_equal "Archiving #{REPO}.", flash[:notice]
    assert_equal 0, Follow.count
  end

  test "the follow of a list goes on each repository, also on one that was just archived" do
    recent = create_archive(url: "https://github.com/someone/recent")
    stopped, = Follow.start!(url: "https://github.com/someone/full", owner: Follow::STASH_OWNER)
    stopped.stop!("archive_limit")
    sign_in_as(:archivist)
    list = [ REPO, "https://example.org/page", recent.url, stopped.url, "ftp://example.org/x.git" ]

    assert_difference("Archive.count", 3) do
      post archives_path, params: { archive: { url: list.join("\n"), follow: "1", follow_until: 30.days.from_now.to_date.iso8601 } }
    end

    assert_response :success
    assert_equal [ REPO, recent.url ].sort, Follow.watching.pluck(:url).sort
    assert_select ".callout-info", text: /Stash follows 2 repositories of the list/
    assert_select ".callout-warning", text: %r{someone/full:.*stays stopped}m
  end

  test "the form offers the follow when one repository of the list has none" do
    Follow.start!(url: REPO, owner: "krater")
    sign_in_as(:archivist)

    get new_archive_path(url: "https://example.org/\n#{REPO}\nhttps://github.com/someone/other")
    assert_select "input[name='archive[follow]']", count: 1
    assert_select "#follow_hint", text: /each repository of the list/

    Follow.start!(url: "https://github.com/someone/other", owner: "krater")
    get new_archive_path(url: "#{REPO}\nhttps://github.com/someone/other")
    assert_select "input[name='archive[follow]']", count: 0
    assert_select "turbo-frame#follow_offer", text: /already follows every repository of the list/
  end

  test "a URL that Ruby cannot parse is no error page" do
    sign_in_as(:archivist)

    get new_archive_path(url: "mailto:x")
    assert_response :success

    post archives_path, params: { archive: { url: "mailto:x" } }
    assert_response :unprocessable_content
  end

  test "the form says so when the repository has an active follow" do
    Follow.start!(url: REPO, owner: "krater")
    sign_in_as(:archivist)

    get new_archive_path(url: "#{REPO}/")

    assert_select "turbo-frame#follow_offer", text: /Stash already follows this URL/
    assert_select "input[name='archive[follow]']", count: 0
  end

  test "an archivist archives a repository and keeps watching it until a day" do
    sign_in_as(:archivist, sub: "PWLARCHIV001")
    day = 30.days.from_now.to_date

    assert_enqueued_with(job: ArchiveJob) do
      post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: day.iso8601 } }
    end

    assert_redirected_to archive_path(Archive.sole)
    follow = Follow.sole
    assert follow.active?
    assert_equal Follow::STASH_OWNER, follow.owner
    assert_equal REPO, follow.url
    assert_equal "PWLARCHIV001", follow.requested_by_sub
    assert_equal day, follow.ends_at.to_date
  end

  test "the follow of the form ends at the end of the day in the zone of the reader" do
    # 11:30 PM on December 30 in New York. In UTC it is December 31 already.
    travel_to Time.utc(2026, 12, 31, 4, 30) do
      sign_in_as(:archivist)
      cookies[:tz] = "America/New_York"

      # The reader's today is not over yet, but yesterday is.
      post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: "2026-12-29" } }
      assert_response :unprocessable_content
      post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: "2026-12-30" } }

      assert_equal Time.utc(2026, 12, 31, 4, 59, 59), Follow.sole.ends_at.change(usec: 0)
      assert_equal "Archiving #{REPO} and following it until Dec 30, 2026, 11:59 PM EST (Dec 31, 2026, 04:59 UTC).", flash[:notice]
    end
  end

  test "the filter for today has the archives of the reader's day" do
    # 11:30 PM on December 30 in New York. In UTC it is December 31 already.
    travel_to Time.utc(2026, 12, 31, 4, 30) do
      today = [ Time.utc(2026, 12, 30, 5), Time.utc(2026, 12, 31, 4, 29) ]
      other = [ Time.utc(2026, 12, 30, 4, 59, 59), Time.utc(2026, 12, 31, 5) ]
      (today + other).each { |time| create_archive(url: "https://example.org/#{time.to_i}", created_at: time) }
      sign_in_as(:viewer)
      cookies[:tz] = "America/New_York"

      get archives_path(from: "2026-12-30", to: "2026-12-30")

      assert_equal today.map { |time| "https://example.org/#{time.to_i}" }.sort, css_select("tbody td.url a").map(&:text).sort
      assert_select ".field-hint", text: "Days are in your time zone, America/New York."
    end
  end

  test "a page made without the time zone of the browser loads again, but not after a form, with a flash or on an error" do
    sign_in_as(:archivist)
    get new_archive_path
    assert_includes response.body, "const mayReload = true;"

    post archives_path, params: { archive: { url: "mailto:x" } }
    assert_response :unprocessable_content
    assert_includes response.body, "const mayReload = false;"

    post archives_path, params: { archive: { url: "https://example.org/" } }
    follow_redirect!
    assert_select "#flash", text: /Archiving/
    assert_includes response.body, "const mayReload = false;"

    sign_in_as(:viewer)
    get new_archive_path
    assert_response :forbidden
    assert_includes response.body, "const mayReload = false;"
  end

  test "no tick, or a URL that is not a repository, starts no follow" do
    sign_in_as(:archivist)
    day = 30.days.from_now.to_date.iso8601

    assert_difference("Archive.count", 2) do
      post archives_path, params: { archive: { url: REPO, follow_until: day } }
      post archives_path, params: { archive: { url: "https://example.org/", follow: "1", follow_until: day } }
    end
    assert_equal 0, Follow.count
  end

  test "a bad end day shows the form again and saves nothing" do
    sign_in_as(:archivist)

    { "" => "Pick the day the follow ends.", "2" * 200 => "Pick the day the follow ends.", 2.days.ago.to_date.iso8601 => "must end in the future" }.each do |day, message|
      assert_no_enqueued_jobs do
        post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: day } }
      end

      assert_response :unprocessable_content
      assert_includes response.body, message
      assert_select "input[name='archive[follow]'][checked]", count: 1
    end
    assert_equal 0, Archive.count
    assert_equal 0, Follow.count
  end

  test "a follow at the archive limit stays stopped, and the archive is made" do
    follow, = Follow.start!(url: REPO, owner: Follow::STASH_OWNER)
    follow.stop!("archive_limit")
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: 30.days.from_now.to_date.iso8601 } }

    assert_redirected_to archive_path(Archive.sole)
    assert_match(/stays stopped/, flash[:alert])
    assert_not follow.reload.active?
  end

  test "a viewer cannot archive a repository and follow it" do
    sign_in_as(:viewer)

    post archives_path, params: { archive: { url: REPO, follow: "1", follow_until: 30.days.from_now.to_date.iso8601 } }

    assert_response :forbidden
    assert_equal 0, Archive.count
    assert_equal 0, Follow.count
  end

  test "the page of a repository offers a follow to an archivist, and not to a viewer" do
    repository = create_archive(url: REPO)
    page = create_archive
    form = "form[action='#{follows_path}'] input[name=ends_on]"

    sign_in_as(:archivist)
    get archive_path(repository)
    assert_select form, count: 1
    get archive_path(page)
    assert_select form, count: 0

    sign_in_as(:viewer)
    get archive_path(repository)
    assert_select form, count: 0
  end

  test "the page of an archive shows the active follow of its URL and its next look" do
    archive = create_archive(url: REPO)
    follow, = Follow.start!(url: REPO, owner: "krater")
    sign_in_as(:archivist)

    get archive_path(archive)
    assert_select ".callout", text: /Stash follows this URL.*krater.*until #{follow.ends_at.utc.strftime("%b %-d, %Y")}, next look/m
    assert_select "form[action='#{follows_path}']", count: 0

    follow.stop!("requested")
    get archive_path(archive)
    assert_select ".callout", text: /Stash follows this URL/, count: 0
    assert_select "form[action='#{follows_path}']", count: 1
  end

  test "the list marks the archives whose URL has an active follow" do
    create_archive(url: "#{REPO}/")
    create_archive(url: "https://github.com/someone/stopped")
    create_archive
    Follow.start!(url: REPO, owner: "krater")
    Follow.start!(url: "https://github.com/someone/stopped", owner: "krater").first.stop!("requested")
    sign_in_as(:viewer)

    get archives_path

    assert_select "tbody tr", count: 3
    assert_select "tbody .badge", text: "followed", count: 1
    assert_select "tbody tr", text: %r{someone/project.*followed}m, count: 1
  end

  test "a bad URL shows the form again" do
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: "ftp://example.org/x" } }

    assert_response :unprocessable_content
    assert_includes response.body, "must be an http or https URL"
  end

  test "a list with good and bad lines archives the good ones and gives a reason for each bad one" do
    sign_in_as(:archivist, sub: "PWLARCHIV001")
    long = "https://example.org/#{"a" * 2048}"
    list = [ "https://example.org/one", "", "  https://example.org/two ", "ftp://example.org/x", "not a url", "http://",
      "http://intranet.example/", long, "https://example.org/one/" ].join("\r\n")

    post archives_path, params: { archive: { url: list, note: "end of the program", project: "prj_1" } }

    assert_response :success
    archives = Archive.order(:url)
    assert_equal %w[https://example.org/one https://example.org/two], archives.map(&:url)
    assert_equal [ "end of the program" ], archives.map(&:note).uniq
    assert_equal [ "PWLARCHIV001" ], archives.map(&:requested_by_sub).uniq
    assert_equal [ "prj_1" ], archives.map { |a| a.reference["project"] }.uniq
    assert_enqueued_jobs 2, only: ArchiveJob

    archives.each { |archive| assert_select "a[href='#{archive_path(archive)}']" }
    reasons = css_select("section[aria-labelledby=refused] tbody tr").map { |row| row.css("td").map { |td| td.text.strip } }
    assert_equal [
      [ "ftp://example.org/x", "Must be an http or https URL" ],
      [ "not a url", "Is not a valid URL" ],
      [ "http://", "Must be an http or https URL" ],
      [ "http://intranet.example/", "Points to a private or internal address" ],
      [ long, "Is too long (maximum is 2048 characters)" ],
      [ "https://example.org/one/", "Is in the list more than once" ]
    ], reasons
  end

  test "the search finds the archives of a list by its batch value" do
    create_archive(url: "https://other.test/")
    sign_in_as(:archivist)
    post archives_path, params: { archive: { url: "https://example.org/one\nhttps://example.org/two" } }

    batch = Archive.where(host: "example.org").map { |a| a.reference["batch"] }.uniq.sole
    assert_select "a[href='#{archives_path(q: batch)}']"

    get archives_path(q: batch)
    assert_includes response.body, "https://example.org/one"
    assert_includes response.body, "https://example.org/two"
    assert_not_includes response.body, "https://other.test/"
  end

  test "a list past the limit archives nothing and stays in the form" do
    sign_in_as(:archivist)
    list = Array.new(51) { |i| "https://example.org/#{i}" }

    assert_no_difference("Archive.count") { post archives_path, params: { archive: { url: list.join("\n") } } }

    assert_response :unprocessable_content
    assert_includes response.body, "list has 51 lines. The limit is 50."
    assert_equal list, css_select("textarea[name='archive[url]']").sole.text.split

    assert_difference("Archive.count", 50) { post archives_path, params: { archive: { url: list.first(50).join("\n") } } }
  end

  test "a list with a note that is too long archives nothing and stays in the form" do
    sign_in_as(:archivist)

    assert_no_difference("Archive.count") do
      post archives_path, params: { archive: { url: "https://example.org/1\nhttps://example.org/2", note: "a" * 2001 } }
    end

    assert_response :unprocessable_content
    assert_includes response.body, "Note is too long"
  end

  test "an empty list shows the form again" do
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: " \r\n " } }

    assert_response :unprocessable_content
    assert_includes response.body, "Url can&#39;t be blank"
  end

  test "a viewer cannot archive a list" do
    sign_in_as(:viewer)

    assert_no_difference("Archive.count") do
      post archives_path, params: { archive: { url: "https://example.org/1\nhttps://example.org/2" } }
    end
    assert_response :forbidden
  end

  test "a URL archived in the last 24 hours is shown, and archived again only when asked" do
    create_archive(url: "https://example.org/old", created_at: 25.hours.ago)
    create_archive(url: "https://example.org/new", created_at: 23.hours.ago)
    newest = create_archive(url: "https://example.org/new", created_at: 2.hours.ago)
    sign_in_as(:archivist)

    assert_difference("Archive.count", 1) do
      post archives_path, params: { archive: { url: "https://example.org/old\nhttps://example.org/new?utm_source=x", note: "n", project: "prj_1" } }
    end
    made = Archive.recent.first
    assert_equal "https://example.org/old", made.url
    assert_select "section[aria-labelledby=recent] a[href='#{archive_path(newest)}']", count: 1

    fields = css_select("section[aria-labelledby=recent] input[name]").map { |input| [ input["name"], input["value"].to_s ] }
    assert_difference("Archive.count", 1) { post archives_path, params: Rack::Utils.parse_nested_query(URI.encode_www_form(fields)) }

    again = Archive.recent.first
    assert_redirected_to archive_path(again)
    assert_equal "https://example.org/new?utm_source=x", again.url
    assert_equal "n", again.note
    assert_equal made.reference, again.reference
    assert_equal "prj_1", again.reference["project"]

    # A second click, or a reload of the answer, finds the archive that the first click made.
    assert_no_difference("Archive.count") { post archives_path, params: Rack::Utils.parse_nested_query(URI.encode_www_form(fields)) }
    assert_select "section[aria-labelledby=recent] a[href='#{archive_path(again)}']"
  end

  test "one URL archived in the last 24 hours is shown and not archived" do
    recent = create_archive(url: "https://example.org/project")
    sign_in_as(:archivist)

    assert_no_difference("Archive.count") { post archives_path, params: { archive: { url: "https://example.org/project" } } }

    assert_response :success
    assert_select "a[href='#{archive_path(recent)}']"
  end

  test "the jobs of a list run after the job of one URL" do
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: "https://example.org/1\nhttps://example.org/2" } }
    post archives_path, params: { archive: { url: "https://example.org/3" } }

    assert_equal [ ArchiveJob::BATCH_PRIORITY, ArchiveJob::BATCH_PRIORITY, nil ], enqueued_jobs.map { |job| job["priority"] }
    assert_nil Archive.find_by!(url: "https://example.org/3").reference["batch"]
  end

  test "an archivist runs an archive again" do
    archive = create_archive_with_captures({ "page" => "done" })
    archive.update!(revision: "b" * 40, previous_revision: "a" * 40, history: "rewritten", default_branch: "main")
    sign_in_as(:archivist, sub: "PWLARCHIV001")

    assert_enqueued_with(job: ArchiveJob, args: [ archive, { attempt: 2 } ]) { post rerun_archive_path(archive) }

    assert_redirected_to archive_path(archive)
    assert_equal 1, archive.reload.captures.count
    assert_equal "queued", archive.status
    assert_nil archive.completed_at
    assert_equal [ "b" * 40, "a" * 40, "rewritten", "main" ], archive.values_at(:revision, :previous_revision, :history, :default_branch),
                 "they describe the stored copy until a new git capture is done"
    assert_equal "archive.rerun", AuditEvent.sole.action
    assert_equal({ "attempt" => 2 }, AuditEvent.sole.details)
  end

  test "a viewer cannot run an archive again" do
    archive = create_archive_with_captures({ "page" => "done" })
    sign_in_as(:viewer)

    assert_no_enqueued_jobs { post rerun_archive_path(archive) }

    assert_response :forbidden
    assert_equal "done", archive.reload.status
  end

  test "a partial archive runs only its failed captures again, or all of them when the form says so" do
    archive = create_archive_with_captures({ "github" => "done", "git" => "failed", "page" => "failed" })
    sign_in_as(:archivist)

    get archive_path(archive)
    assert_select "button", text: "Run failed again"
    assert_select "form input[name=captures][value=all]", count: 1

    assert_enqueued_with(job: ArchiveJob, args: [ archive, { attempt: 2, methods: %w[git page] } ]) do
      post rerun_archive_path(archive)
    end

    archive.reload.refresh_status!
    assert_enqueued_with(job: ArchiveJob, args: [ archive, { attempt: 2 } ]) do
      post rerun_archive_path(archive), params: { captures: "all" }
    end
  end

  test "an archive that is still running does not start another run" do
    archive = create_archive_with_captures({ "page" => "running" })
    sign_in_as(:archivist)

    assert_no_enqueued_jobs { post rerun_archive_path(archive) }

    assert_redirected_to archive_path(archive)
    assert_equal "running", archive.reload.status
    assert_equal 0, AuditEvent.count
  end

  test "the page shows the newest run first and the earlier ones under Earlier runs" do
    archive = create_archive_with_captures({ "page" => "done", "git" => "done" })
    old = archive.captures.find_by(method_name: "page")
    new = archive.captures.create!(method_name: "page", status: "failed", attempt: 2)
    archive.refresh_status!
    sign_in_as(:viewer)

    get archive_path(archive)

    assert_select "details#run-1", count: 1
    assert_select "details#run-1 code", text: old.public_id
    assert_select "details#run-1 code", text: new.public_id, count: 0
    assert_select "details#run-1 code", text: archive.captures.find_by(method_name: "git").public_id, count: 0
    assert_operator response.body.index(new.public_id), :<, response.body.index("Earlier runs")
  end

  test "only an admin deletes, and only with a reason" do
    archive = create_archive_with_captures({ "page" => "done" })

    sign_in_as(:archivist)
    delete archive_path(archive), params: { reason: "test" }
    assert_response :forbidden

    sign_in_as(:admin, sub: "PWLADMIN0001")
    delete archive_path(archive)
    assert_redirected_to archive_path(archive)
    assert Archive.exists?(archive.id)

    delete archive_path(archive), params: { reason: "a duplicate" }
    assert_redirected_to archives_path
    assert_not Archive.exists?(archive.id)

    event = AuditEvent.sole
    assert_equal "archive.deleted", event.action
    assert_equal "PWLADMIN0001", event.actor_sub
    assert_equal archive.public_id, event.subject_public_id
    assert_equal "a duplicate", event.reason
    assert_equal archive.url, event.details["url"]
  end

  test "a lost original shows a badge on the archive page, the list and the timeline" do
    archive = create_archive
    pages = [ archives_path, archive_path(archive), timeline_archives_path(url: archive.url) ]
    sign_in_as(:viewer)

    { "live" => nil, "unknown" => nil, "gone" => "original is gone", "not_public" => "original is gone or private" }.each do |state, text|
      archive.update!(source_state: state, source_checked_at: Time.current)
      pages.each do |path|
        get path

        assert_response :success
        assert_equal [ text ].compact, css_select(".badge").map { |b| b.text.strip }.grep(/original/), "#{path} #{state}"
      end
    end
  end

  test "the delete form warns when the archive is the only copy" do
    lost, other = Array.new(2) do
      create_archive_with_captures({ "page" => "done" }).tap { |a| a.update!(source_state: "gone", source_checked_at: Time.current) }
    end
    file = { role: "original", filename: "page.mhtml", content_type: "multipart/related", sha256: "0" * 64 }
    sign_in_as(:admin)

    get archive_path(lost)
    assert_not_includes response.body, "This is the only copy", "an archive with no files is no copy"

    lost.captures.first.artifacts.create!(**file)
    get archive_path(lost)
    assert_includes response.body, "This is the only copy"
    assert_select "form[data-turbo-confirm='The original is lost. Delete this copy and its files?']"

    other.captures.first.artifacts.create!(**file)
    get archive_path(lost)
    assert_not_includes response.body, "This is the only copy"
    # The other one can be a copy of the error page, so the warning stays.
    assert_includes response.body, "This can be the only good copy"
    assert_includes response.body, "1 other archive"
    assert_select "form[data-turbo-confirm^='The original is lost.']"

    lost.update!(source_state: "live")
    get archive_path(lost)
    assert_not_includes response.body, "1 other archive"
    assert_select "form[data-turbo-confirm='Delete this archive and its files?']"
  end

  test "an unknown id, a raw UUID and a numeric id are 404" do
    archive = create_archive
    sign_in_as(:viewer)

    get archive_path("nope")
    assert_response :not_found

    get archive_path(archive.id)
    assert_response :not_found

    get archive_path(1)
    assert_response :not_found

    get archive_path(archive.public_id)
    assert_response :success
  end

  test "routes hold the encoded id without the prefix" do
    archive = create_archive

    assert_equal "/archives/#{archive.encoded_id}", archive_path(archive)
  end

  # An archive of a repository with its refs.txt, as the git capture stores it.
  def repository_archive(refs, at:, url: "https://github.com/someone/project", status: "done")
    archive = create_archive(url: url, revision: "a" * 40, created_at: at)
    capture = archive.captures.create!(method_name: "git", status: status, position: 0, finished_at: at)
    text = "HEAD -> refs/heads/main\n" + refs.map { |name, sha| "#{sha * 40} refs/#{name}\n" }.join
    artifact = capture.artifacts.build(role: "metadata", filename: "refs.txt", content_type: "text/plain",
      byte_size: text.bytesize, sha256: Digest::SHA256.hexdigest(text))
    artifact.file.attach(io: StringIO.new(text), filename: "refs.txt", content_type: "text/plain")
    artifact.save!
    archive
  end

  test "the timeline loads the branches and tags that moved since the archive before" do
    first = repository_archive({ "heads/main" => "a", "heads/old" => "a" }, at: 3.days.ago)
    same = repository_archive({ "heads/main" => "a", "heads/old" => "a" }, at: 2.days.ago)
    failed = repository_archive({ "heads/main" => "c" }, at: 1.day.ago, status: "failed")
    moved = repository_archive({ "heads/main" => "b", "heads/<i>x" => "b", "tags/v1" => "b", "heads/gh-pages" => "b" }, at: 1.hour.ago)
    sign_in_as(:viewer)

    get timeline_archives_path(url: moved.url)
    assert_select "turbo-frame", count: 1
    assert_select "turbo-frame[loading=lazy][src=?]", refs_archive_path(moved)

    get refs_archive_path(moved)
    assert_response :success
    assert_select "turbo-frame#refs_#{moved.encoded_id} p", count: 4
    text = css_select("turbo-frame p").map { |p| p.text.squish }
    assert_equal [ "New branches: <i>x", "Branches moved: main", "Branches removed: old", "New tags: v1" ], text
    assert_select "a[href=?]", "https://github.com/someone/project/compare/#{"a" * 40}...#{"b" * 40}", text: "main"

    get refs_archive_path(same)
    assert_select "turbo-frame", text: /No branch or tag that a follow watches moved/

    [ first, failed ].each do |archive|
      get refs_archive_path(archive)
      assert_response :not_found
    end
  end

  test "a long list of refs is cut, and a refs.txt that is too large is not read" do
    repository_archive({ "heads/main" => "a" }, at: 2.days.ago)
    moved = repository_archive((1..25).to_h { |i| [ "tags/v#{i}", "a" ] }, at: 1.day.ago)
    sign_in_as(:viewer)

    get refs_archive_path(moved)
    assert_select "turbo-frame p", text: /and 5 more/

    moved.artifacts.sole.update_columns(byte_size: ArchivesController::MAX_REFS_BYTES + 1)
    get refs_archive_path(moved)
    assert_select "turbo-frame", text: /Too many branches and tags/
  end

  test "signed out, the branches and tags go to sign-in" do
    archive = repository_archive({ "heads/main" => "a" }, at: 1.day.ago)

    get refs_archive_path(archive)
    assert_redirected_to sign_in_path
  end
end
