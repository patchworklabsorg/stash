require "test_helper"

# Follows::Check decides when a followed source gets a new archive. The GitHub API is stubbed by
# WebMock: nothing reaches GitHub.
class Follows::CheckTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  REPO = "https://github.com/someone/project".freeze
  REPO_API = "https://api.github.com/repos/someone/project".freeze

  def follow_for(url, **attributes)
    follow, = Follow.start!(url: url, owner: "krater", reference: { "project" => "prj_1", "submission" => "sub_1" })
    follow.update!(attributes) if attributes.any?
    follow
  end

  def pushed(at)
    stub_request(:get, REPO_API).to_return(status: 200, body: JSON.generate(default_branch: "main", pushed_at: at))
  end

  def finished_archive(follow, status: "done", at: Time.current)
    archive = create_archive(url: follow.url, follow: follow, status: status, created_at: at)
    follow.update!(last_archive: archive, archives_count: follow.archives_count + 1)
    archive
  end

  test "the first look archives the source, without the submission key, and sets the next look" do
    pushed("2026-12-01T00:00:00Z")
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
    assert_equal "github:main:2026-12-01T00:00:00Z", follow.fingerprint
    assert_in_delta now + 6.hours, follow.next_check_at, 1
  end

  test "a repository with no new push gets no new archive" do
    pushed("2026-12-01T00:00:00Z")
    follow = follow_for(REPO, fingerprint: "github:main:2026-12-01T00:00:00Z")
    finished_archive(follow)

    assert_no_enqueued_jobs { assert_nil Follows::Check.call(follow) }
    assert_not_nil follow.reload.last_checked_at
  end

  test "a new push gets a new archive" do
    pushed("2026-12-02T00:00:00Z")
    follow = follow_for(REPO, fingerprint: "github:main:2026-12-01T00:00:00Z")
    finished_archive(follow)

    assert Follows::Check.call(follow)
    assert_equal 2, follow.reload.archives_count
  end

  test "a failed last archive is tried again, even with no new push" do
    pushed("2026-12-01T00:00:00Z")
    follow = follow_for(REPO, fingerprint: "github:main:2026-12-01T00:00:00Z")
    finished_archive(follow, status: "failed")

    assert Follows::Check.call(follow)
  end

  test "nothing new starts while the last archive runs" do
    follow = follow_for(REPO)
    follow.update!(last_archive: create_archive(url: REPO, follow: follow, status: "running"))

    assert_nil Follows::Check.call(follow)
    assert_not_requested :get, REPO_API
  end

  test "a source with no change check is archived once the last archive is a day old" do
    follow = follow_for("https://example.org/demo")
    finished_archive(follow, at: 23.hours.ago)
    assert_nil Follows::Check.call(follow)

    follow.last_archive.update!(created_at: 25.hours.ago)
    assert Follows::Check.call(follow)
  end

  test "a repository that GitHub does not show has no fingerprint, so it is archived daily" do
    stub_request(:get, REPO_API).to_return(status: 404)
    stub_request(:get, %r{api.github.com/user/repository_invitations}).to_return(status: 200, body: "[]")
    follow = follow_for(REPO, fingerprint: "github:main:2026-12-01T00:00:00Z")
    finished_archive(follow, at: 2.hours.ago)

    with_env("GITHUB_TOKEN" => "ghp_test") { assert_nil Follows::Check.call(follow) }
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
