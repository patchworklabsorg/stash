require "test_helper"

# Follows::Check decides when a followed source gets a new archive. The GitHub API is stubbed by
# WebMock: nothing reaches GitHub.
class Follows::CheckTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  REPO = "https://github.com/someone/project".freeze
  REPO_API = "https://api.github.com/repos/someone/project".freeze
  OLD = "a" * 40
  NEW = "b" * 40

  def follow_for(url, **attributes)
    follow, = Follow.start!(url: url, owner: "krater", reference: { "project" => "prj_1", "submission" => "sub_1" })
    follow.update!(attributes) if attributes.any?
    follow
  end

  # The head of the default branch, as GitHub answers it.
  def head(sha)
    stub_request(:get, REPO_API).to_return(status: 200, body: JSON.generate(default_branch: "main"))
    stub_request(:get, "#{REPO_API}/branches/main").to_return(status: 200, body: JSON.generate(commit: { sha: sha }))
  end

  def add_archive(follow, status: "done", revision: OLD, at: Time.current)
    archive = create_archive(url: follow.url, follow: follow, status: status, revision: revision, created_at: at, updated_at: at)
    follow.update!(last_archive: archive, archives_count: follow.archives_count + 1)
    archive
  end

  test "the first look archives the source, without the submission key, and sets the next look" do
    head(OLD)
    follow = follow_for(REPO)
    now = Time.current

    archive = nil
    assert_enqueued_with(job: ArchiveJob) { archive = Follows::Check.call(follow, now: now) }

    assert_equal follow, archive.follow
    assert_equal "krater", archive.client_id
    assert_equal({ "project" => "prj_1" }, archive.reference)
    assert_nil archive.submission_ref
    follow.reload
    assert_equal archive, follow.last_archive
    assert_equal 1, follow.archives_count
    assert_equal "git:#{OLD}", follow.fingerprint
    assert_in_delta now + 6.hours, follow.next_check_at, 1
  end

  test "the same head commit gets no new archive, whatever else was pushed" do
    head(OLD)
    follow = follow_for(REPO)
    add_archive(follow, at: 3.days.ago)

    assert_no_enqueued_jobs { assert_nil Follows::Check.call(follow) }
    assert_not_nil follow.reload.last_checked_at
  end

  test "a new head commit gets a new archive" do
    head(NEW)
    follow = follow_for(REPO)
    add_archive(follow)

    assert Follows::Check.call(follow)
    assert_equal "git:#{NEW}", follow.reload.fingerprint
  end

  test "a GitLab repository with the same head gets no new archive, and with a new head it gets one" do
    follow = follow_for("https://gitlab.com/group/project")
    add_archive(follow, at: 3.days.ago)

    remote = ->(sha) { Capturers::Subprocess::Result.new(status: Struct.new(:success?).new(true), output: "#{sha}\tHEAD\n") }
    stub_method(Capturers::Subprocess, :run, remote.call(OLD)) do
      assert_no_enqueued_jobs { assert_nil Follows::Check.call(follow) }
    end
    stub_method(Capturers::Subprocess, :run, remote.call(NEW)) { assert Follows::Check.call(follow) }
    assert_equal "git:#{NEW}", follow.reload.fingerprint
  end

  test "with watch all, a new tag gets a new archive, and the same refs get none" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all")
    answer = lambda do |*tags|
      lines = [ "#{OLD}\tHEAD", "#{OLD}\trefs/heads/main", *tags.map { |tag| "#{OLD}\trefs/tags/#{tag}" } ]
      Capturers::Subprocess::Result.new(status: Struct.new(:success?).new(true), output: lines.join("\n") + "\n")
    end
    look = ->(*tags) { stub_method(Capturers::Subprocess, :run, answer.call(*tags)) { Follows::Check.call(follow) } }

    assert look.call("v1")
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil look.call("v1")
    assert look.call("v1", "v2")
  end

  test "with watch all, a host that gave no answer once does not make the same refs look new" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all", fingerprint: "refs:1")
    add_archive(follow, at: 25.hours.ago)

    assert Follows::Check.call(follow, fingerprint: nil), "the daily archive"
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
    assert Follows::Check.call(follow, fingerprint: "refs:2")
  end

  test "with watch all, a deleted last archive is made again" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all", fingerprint: "refs:1")
    add_archive(follow, at: 2.days.ago)
    add_archive(follow, at: 1.day.ago).destroy!

    assert Follows::Check.call(follow.reload, fingerprint: "refs:1")
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
  end

  test "a follow that turns to watch all gets a new archive once" do
    follow = follow_for(REPO, fingerprint: "git:#{OLD}")
    add_archive(follow)
    Follow.start!(url: REPO, owner: "krater", reference: { "project" => "prj_1" }, watch: "all")
    follow.reload

    assert Follows::Check.call(follow, fingerprint: "refs:1")
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
  end

  test "a fingerprint from the caller is used as it is" do
    follow = follow_for(REPO)
    add_archive(follow)

    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}")
    assert Follows::Check.call(follow, fingerprint: "git:#{NEW}")
    assert_not_requested :get, REPO_API
  end

  test "a failed archive is tried again once a day, and after three failures in a row only on a change" do
    follow = follow_for(REPO)
    add_archive(follow, status: "failed", revision: nil, at: 2.hours.ago)
    follow.update!(fingerprint: "git:#{OLD}")
    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}"), "too soon"

    follow.last_archive.update_columns(updated_at: 25.hours.ago)
    assert Follows::Check.call(follow, fingerprint: "git:#{OLD}"), "a day later"

    follow.last_archive.update_columns(status: "failed", created_at: 26.hours.ago, updated_at: 26.hours.ago)
    add_archive(follow, status: "failed", revision: nil, at: 25.hours.ago)
    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}"), "three failures in a row"
    assert Follows::Check.call(follow, fingerprint: "git:#{NEW}"), "the source changed"
  end

  test "an archive whose git capture failed is tried again a day later, even with the page captured" do
    follow = follow_for("https://gitlab.com/group/project", fingerprint: "git:#{OLD}")
    archive = add_archive(follow, status: "partial", revision: nil, at: 2.hours.ago)
    archive.captures.create!(method_name: "git", status: "failed", position: 0)
    archive.captures.create!(method_name: "page", status: "done", position: 1)
    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}"), "too soon"

    archive.update_columns(updated_at: 25.hours.ago)
    assert Follows::Check.call(follow, fingerprint: "git:#{OLD}"), "a day later"
  end

  test "a git capture that a rerun fixed no longer counts as failed" do
    follow = follow_for("https://gitlab.com/group/project", fingerprint: "git:#{OLD}")
    archive = add_archive(follow, status: "done", at: 25.hours.ago)
    archive.captures.create!(method_name: "git", status: "failed")
    archive.captures.create!(method_name: "git", status: "done", attempt: 2)

    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}")
  end

  test "a host that gives no answer keeps the daily schedule when only the git capture fails" do
    follow = follow_for("https://gitlab.com/explore/projects")
    3.times do |i|
      archive = add_archive(follow, status: "partial", revision: nil, at: (3 - i).days.ago - 1.hour)
      archive.captures.create!(method_name: "git", status: "failed", position: 0)
    end

    assert Follows::Check.call(follow, fingerprint: nil)
  end

  test "a source with no change check that failed three times is tried again a week later" do
    follow = follow_for("https://example.org/demo")
    3.times { |i| add_archive(follow, status: "failed", revision: nil, at: (2 + i).days.ago) }
    follow.update!(last_archive: follow.archives.reorder(created_at: :desc).first)
    assert_nil Follows::Check.call(follow)

    follow.last_archive.update_columns(updated_at: 8.days.ago)
    assert Follows::Check.call(follow)
  end

  test "a rerun of an old last archive counts as running" do
    follow = follow_for(REPO)
    archive = add_archive(follow, status: "queued", revision: nil, at: 10.days.ago)
    archive.touch

    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}")
  end

  test "nothing new starts while the last archive runs" do
    follow = follow_for(REPO)
    add_archive(follow, status: "running", at: 1.hour.ago)

    assert_nil Follows::Check.call(follow)
    assert_not_requested :get, REPO_API
  end

  test "an archive that never finished does not block the follow" do
    follow = follow_for(REPO)
    add_archive(follow, status: "queued", revision: nil, at: Follows::Check.stuck_after.ago - 1.minute)

    assert Follows::Check.call(follow, fingerprint: "git:#{OLD}")
  end

  test "when the last archive was deleted, the newest one left counts" do
    follow = follow_for(REPO)
    add_archive(follow, at: 2.days.ago)
    add_archive(follow, at: 1.day.ago).destroy!

    assert_nil Follows::Check.call(follow.reload, fingerprint: "git:#{OLD}")
  end

  test "a source with no change check is archived once the last archive is a day old" do
    follow = follow_for("https://example.org/demo")
    add_archive(follow, revision: nil, at: 23.hours.ago)
    assert_nil Follows::Check.call(follow)

    follow.last_archive.update_columns(created_at: 25.hours.ago)
    assert Follows::Check.call(follow)
  end

  test "a repository that GitHub does not show has no fingerprint" do
    stub_request(:get, REPO_API).to_return(status: 404)
    stub_request(:get, %r{api.github.com/user/repository_invitations}).to_return(status: 200, body: "[]")
    follow = follow_for(REPO)

    with_env("GITHUB_TOKEN" => "ghp_test") { assert_nil Follows::Fingerprint.for(follow) }
  end

  test "a network error gives no fingerprint" do
    stub_request(:get, REPO_API).to_raise(EOFError)

    assert_nil Follows::Fingerprint.for(follow_for(REPO))
  end

  test "a follow past its end time stops as ended" do
    follow = follow_for(REPO)
    follow.update_columns(ends_at: 1.minute.ago)

    assert_no_enqueued_jobs { Follows::Check.call(follow) }
    assert_equal "ended", follow.reload.state
  end

  test "a follow with the most archives stops" do
    follow = follow_for(REPO, archives_count: 3)

    with_env("FOLLOW_MAX_ARCHIVES" => "3") { Follows::Check.call(follow) }

    assert_equal "archive_limit", follow.reload.stop_reason
  end
end
