require "test_helper"

class ArchiveFilterTest < ActiveSupport::TestCase
  def filter(params)
    ArchiveFilter.new(ActionController::Parameters.new(params))
  end

  def assert_filters(params, *expected)
    assert_equal expected.map(&:url).sort, filter(params).apply(Archive.all).map(&:url).sort, params.inspect
  end

  def failed_archive(url, codes)
    archive = create_archive_with_captures(codes.transform_values { "failed" }, url: url)
    codes.each { |method, code| archive.captures.find_by(method_name: method).update!(error_code: code) }
    archive
  end

  test "no value, or a blank one, does not filter" do
    archive = create_archive

    assert_filters({}, archive)
    assert_filters({ q: "", kind: " ", reference: { project: "" } }, archive)
    assert_not filter({ q: "", kind: " " }).any?
  end

  test "filters by kind" do
    repo = create_archive(url: "https://github.com/a/b")
    create_archive

    assert_filters({ kind: "repo" }, repo)
  end

  test "filters by status" do
    done = create_archive_with_captures({ "page" => "done" }, url: "https://example.org/done")
    create_archive

    assert_filters({ status: "done" }, done)
  end

  test "filters by the method that failed in the newest attempt" do
    failed = create_archive_with_captures({ "git" => "failed", "page" => "done" }, url: "https://example.org/a")
    rerun = create_archive_with_captures({ "git" => "failed" }, url: "https://example.org/b")
    rerun.captures.create!(method_name: "git", status: "done", attempt: 2)

    assert_filters({ failed_method: "git" }, failed)
    assert_filters({ failed_method: "page" })
    assert_equal [ "failed_method" ], filter({ failed_method: "nope" }).errors
  end

  test "filters by the code of the problem, not by every failed capture" do
    private_repo = failed_archive("https://example.org/a", "git" => "blocked", "page" => "not_public")
    blocked = failed_archive("https://example.org/b", "git" => "blocked", "page" => "timeout")
    no_code = failed_archive("https://example.org/c", "git" => nil)
    create_archive_with_captures({ "page" => "done" }, url: "https://example.org/d")

    assert_filters({ error_code: "not_public" }, private_repo)
    assert_filters({ error_code: "blocked" }, blocked)
    assert_filters({ error_code: "timeout" })
    assert_filters({ error_code: "tool_failed" }, no_code)
  end

  test "a problem that a rerun fixed or changed does not match its old code" do
    fixed = failed_archive("https://example.org/a", "git" => "blocked")
    fixed.captures.create!(method_name: "git", status: "done", attempt: 2)
    changed = failed_archive("https://example.org/b", "git" => "blocked")
    changed.captures.create!(method_name: "git", status: "failed", error_code: "timeout", attempt: 2)

    assert_filters({ error_code: "blocked" })
    assert_filters({ error_code: "timeout" }, changed)
  end

  test "the SQL of with_problem agrees with Archive#problem for every pair of codes" do
    codes = [ nil, *Capturers::CODES ]
    codes.product(codes).each_with_index do |(first, second), i|
      failed_archive("https://example.org/#{i}", "git" => first, "page" => second)
    end

    by_code = Archive.includes(:captures).group_by { |archive| archive.problem[:code] }
    Capturers::CODES.each do |code|
      assert_equal by_code[code].map(&:id).sort, Archive.with_problem(code).ids.sort, code
    end
  end

  test "filters by host, with or without www, in any case" do
    plain = create_archive(url: "https://youtube.com/a")
    www = create_archive(url: "https://www.youtube.com/b")
    create_archive(url: "https://music.youtube.com/c")

    assert_filters({ host: "YouTube.com" }, plain, www)
    assert_filters({ host: "www.youtube.com" }, plain, www)
  end

  test "filters by app" do
    app = create_archive(url: "https://example.org/a", client_id: "app-one")
    create_archive(url: "https://example.org/b", client_id: "app-two")
    create_archive(url: "https://example.org/c", requested_by_sub: "PWLARCHIV001")

    assert_filters({ app: "app-one" }, app)
  end

  test "filters by what made the archive, with the same words as archive_source" do
    follow, = Follow.start!(url: "https://example.org/a", owner: "app-one")
    [ nil, follow ].product([ nil, "PWLARCHIV001" ], [ nil, "app-one" ]).each_with_index do |(from, sub, app), i|
      create_archive(url: "https://example.org/#{i}", follow: from, requested_by_sub: sub, client_id: app)
    end

    sources = Archive.all.group_by { |archive| ApplicationController.helpers.archive_source(archive) }
    assert_equal %w[follow person request], sources.keys.sort
    sources.each { |source, archives| assert_filters({ via: source }, *archives) }
  end

  test "filters by whole UTC days, both ends included, or by an exact time" do
    first = create_archive(url: "https://example.org/a", created_at: Time.utc(2026, 12, 14, 0, 0, 0))
    last = create_archive(url: "https://example.org/b", created_at: Time.utc(2026, 12, 15, 23, 59, 59))
    create_archive(url: "https://example.org/c", created_at: Time.utc(2026, 12, 13, 23, 59, 59))
    after = create_archive(url: "https://example.org/d", created_at: Time.utc(2026, 12, 16))

    assert_filters({ from: "2026-12-14", to: "2026-12-15" }, first, last)
    assert_filters({ from: "2026-12-16" }, after)
    assert_filters({ from: "2026-12-15T19:00:00-05:00" }, after)
  end

  test "a day in another zone starts and ends at midnight there, also when the clock changes" do
    url = ->(time) { "https://example.org/#{time.to_i}" }
    # November 1, 2026 has 25 hours in New York: 04:00 UTC to 05:00 UTC the next day.
    times = [ Time.utc(2026, 11, 1, 3, 59, 59), Time.utc(2026, 11, 1, 4), Time.utc(2026, 11, 2, 4, 59, 59), Time.utc(2026, 11, 2, 5) ]
    times.each { |time| create_archive(url: url.call(time), created_at: time) }
    day = ActionController::Parameters.new(from: "2026-11-01", to: "2026-11-01")

    found = ArchiveFilter.new(day, zone: "America/New_York").apply(Archive.all)
    assert_equal times[1..2].map(&url), found.order(:created_at).pluck(:url)
  end

  test "a day has both of its last hours where the clock goes back at midnight" do
    # In Santiago, 11 PM on April 3, 2027 comes twice. April 4 starts at 04:00 UTC.
    archive = create_archive(created_at: Time.utc(2027, 4, 4, 3, 30))
    found = ->(day) { ArchiveFilter.new(ActionController::Parameters.new(from: day, to: day), zone: "America/Santiago").apply(Archive.all).to_a }

    assert_equal [ archive ], found.call("2027-04-03")
    assert_empty found.call("2027-04-04")
    travel_to(Time.utc(2027, 1, 1)) { assert_equal Time.utc(2027, 4, 4, 3, 59, 59), Follow.ends_at_for("2027-04-03", "America/Santiago").change(usec: 0) }
  end

  test "filters by project and patch" do
    one = create_archive(url: "https://example.org/a", reference: { "project" => "prj_1", "patch" => "ganymede" })
    two = create_archive(url: "https://example.org/b", reference: { "project" => "prj_12", "patch" => "ganymede" })
    number = create_archive(url: "https://example.org/c", reference: { "project" => 7 })

    assert_filters({ reference: { project: "prj_1" } }, one)
    assert_filters({ reference: { patch: "ganymede" } }, one, two)
    assert_filters({ reference: { project: "7" } }, number)

    long = create_archive(url: "https://example.org/d", reference: { "project" => "p" * 201 })
    assert_filters({ reference: { project: "p" * 201 } }, long)
  end

  test "filters apply together, and with the search term" do
    match = create_archive(url: "https://github.com/a/stash", client_id: "app-one")
    create_archive(url: "https://github.com/a/other", client_id: "app-one")
    create_archive(url: "https://github.com/b/stash", client_id: "app-two")
    create_archive(url: "https://example.org/stash", client_id: "app-one")

    assert_filters({ kind: "repo", app: "app-one", q: "stash" }, match)
  end

  test "a bad value is an error and matches nothing" do
    create_archive
    { kind: "nope", status: "nope", error_code: "nope", via: "nope", from: "2026-13-01", to: "yesterday",
      host: [ "a" ], q: { a: "b" }, reference: "prj_1" }.each do |key, value|
      bad = filter({ key => value })

      assert_equal [ key.to_s ], bad.errors
      assert_empty bad.apply(Archive.all)
    end
    assert_equal [ "reference[project]" ], filter({ reference: { project: [ "a" ] } }).errors
    assert_equal [ "reference[submission]" ], filter({ reference: { submission: "sub_1", project: "prj_1" } }).errors
    %w[12026-01-01T00:00:00Z 2026-02-31T08:00:00Z 2026-12-14T08:00:00].each do |time|
      assert_equal [ "from" ], filter({ from: time }).errors, time
    end
  end

  test "a null byte does not reach the database" do
    assert_empty filter({ q: "a\0b", app: "a\0b" }).apply(Archive.all)
  end
end
