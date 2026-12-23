require "test_helper"

# Follows::Check decides when a followed source gets a new archive. The GitHub API is stubbed by
# WebMock: nothing reaches GitHub.
class Follows::CheckTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  REPO = "https://github.com/someone/project".freeze
  REPO_API = "https://api.github.com/repos/someone/project/commits?per_page=1".freeze
  OLD = "a" * 40
  NEW = "b" * 40

  def follow_for(url, **attributes)
    follow, = Follow.start!(url: url, owner: "krater", reference: { "project" => "prj_1", "submission" => "sub_1" })
    follow.update!(attributes) if attributes.any?
    follow
  end

  # The head of the default branch, as GitHub answers it.
  def head(sha)
    stub_request(:get, REPO_API).to_return(status: 200, body: JSON.generate([ { sha: sha } ]))
  end

  # A look at `now` that saw the head commit `sha`.
  def look(follow, sha, now:)
    Follows::Check.call(follow, now: now, fingerprint: sha && "git:#{sha}")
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
    assert_in_delta now + 15.minutes, follow.next_check_at, 1
  end

  test "the same head commit gets no new archive, whatever else was pushed" do
    head(OLD)
    follow = follow_for(REPO)
    add_archive(follow, at: 3.days.ago)

    assert_no_enqueued_jobs { assert_nil Follows::Check.call(follow) }
    assert_not_nil follow.reload.last_checked_at
  end

  test "a new head commit gets a new archive once it stayed the same for 30 minutes" do
    head(NEW)
    follow = follow_for(REPO)
    add_archive(follow, at: 1.day.ago)
    now = Time.current

    assert_nil Follows::Check.call(follow, now: now)
    assert_equal "git:#{NEW}", follow.reload.pending_fingerprint
    assert_nil Follows::Check.call(follow, now: now + 15.minutes)
    assert Follows::Check.call(follow, now: now + 30.minutes)
    follow.reload
    assert_equal "git:#{NEW}", follow.fingerprint
    assert_nil follow.pending_fingerprint
    assert_nil follow.pending_at
    assert_nil follow.first_change_at
  end

  test "a burst of pushes makes one archive, of the last push" do
    follow = follow_for(REPO)
    add_archive(follow, at: 1.day.ago)
    now = Time.current

    # Four pushes, each seen by one look, then no more.
    shas = %w[1 2 3 4 4 4].map { |digit| digit * 40 }
    archives = shas.each_with_index.filter_map { |sha, i| look(follow, sha, now: now + (i * 15).minutes) }

    assert_equal 1, archives.size
    assert_equal "git:#{"4" * 40}", follow.fingerprint
  end

  test "a repository that never goes quiet gets an archive at the maximum wait" do
    follow = follow_for(REPO)
    add_archive(follow, at: 1.day.ago)
    now = Time.current

    looks = (0..24).map { |i| look(follow, format("%040x", i + 1), now: now + (i * 15).minutes) }

    assert looks.last, "6 hours after the first change"
    assert_equal 1, looks.compact.size
  end

  test "a push that is taken back before the archive leaves nothing to archive" do
    follow = follow_for(REPO)
    add_archive(follow, at: 1.day.ago)

    assert_nil look(follow, NEW, now: Time.current)
    assert_nil look(follow, OLD, now: 15.minutes.from_now)
    assert_nil follow.reload.first_change_at
    assert_nil look(follow, NEW, now: 7.hours.from_now), "a new change starts a new wait"
  end

  test "two archives of changes are at least the maximum wait apart" do
    follow = follow_for(REPO, pending_fingerprint: "git:#{NEW}", pending_at: 1.hour.ago, first_change_at: 1.hour.ago)
    add_archive(follow, at: 2.hours.ago)

    assert_nil look(follow, NEW, now: Time.current)
    assert look(follow, NEW, now: 4.hours.from_now + 1.minute)
  end

  test "once half of the archives are used, the rest is spread over the time that is left" do
    follow = follow_for(REPO, pending_fingerprint: "git:#{NEW}", pending_at: 1.day.ago, first_change_at: 1.day.ago)
    add_archive(follow, at: 1.day.ago)
    # 45 archives for 91 days: a little over two days each.
    follow.update!(archives_count: 55)

    assert_nil look(follow, NEW, now: Time.current)
    assert look(follow, NEW, now: 25.hours.from_now)
  end

  test "a new push after a failed archive does not wait for the spread" do
    follow = follow_for(REPO, fingerprint: "git:#{OLD}")
    add_archive(follow, status: "failed", revision: nil, at: 7.hours.ago)
    follow.update!(archives_count: 55)
    now = Time.current

    assert_nil look(follow, NEW, now: now)
    assert look(follow, NEW, now: now + 30.minutes)
  end

  test "after two failed archives in a row a new push waits for the spread" do
    follow = follow_for(REPO, fingerprint: "git:#{OLD}")
    2.times { |i| add_archive(follow, status: "failed", revision: nil, at: (14 - (i * 7)).hours.ago) }
    follow.update!(archives_count: 55)
    now = Time.current

    assert_nil look(follow, NEW, now: now)
    assert_nil look(follow, NEW, now: now + 30.minutes)
  end

  test "the archives of a repository that never goes quiet last until the follow ends" do
    follow = follow_for(REPO)
    start = Time.current
    times = []
    with_env("FOLLOW_MAX_ARCHIVES" => "10", "FOLLOW_LOOK_MINUTES" => "60") do
      follow.update!(ends_at: start + 10.days)
      (0..241).each do |hour|
        now = start + hour.hours
        break unless follow.active?

        archive = look(follow, format("%040x", hour + 1), now: now) or next
        times << now
        archive.update_columns(status: "done", revision: follow.fingerprint.delete_prefix("git:"), created_at: now, updated_at: now)
      end
    end

    assert_equal 10, times.size
    assert_operator times.last, :>=, start + 9.5.days
  end

  test "a change that waits when the follow ends is archived, then the follow stops" do
    follow = follow_for(REPO, pending_fingerprint: "git:#{NEW}", pending_at: 5.minutes.ago, first_change_at: 5.minutes.ago)
    add_archive(follow, at: 1.hour.ago)
    follow.update_columns(ends_at: 1.minute.ago)

    assert look(follow, nil, now: Time.current)
    assert_equal "ended", follow.reload.state
    assert_equal "git:#{NEW}", follow.fingerprint
    assert_nil follow.pending_fingerprint
  end

  test "a follow ends even when its last change cannot be archived" do
    follow = follow_for(REPO, pending_fingerprint: "git:#{NEW}", pending_at: 5.minutes.ago, first_change_at: 5.minutes.ago)
    follow.update_columns(ends_at: 1.minute.ago)

    stub_method(NetworkGuard, :private_host?, true) { assert_nil look(follow, nil, now: Time.current) }
    assert_equal "ended", follow.reload.state
    assert_equal 0, follow.archives_count
  end

  test "one look without an answer makes no archive; a day without one does" do
    follow = follow_for(REPO)
    add_archive(follow, at: 3.days.ago)
    now = Time.current
    look(follow, OLD, now: now)

    assert_nil look(follow, nil, now: now + 15.minutes)
    assert_in_delta now + 75.minutes, follow.next_check_at, 1
    assert look(follow, nil, now: now + 25.hours)
    assert_in_delta now + 26.hours, follow.next_check_at, 1
  end

  # A done archive of a page that has a page.txt. No file: Check only asks if there is one.
  def add_page_archive(follow, at:, status: "done")
    archive = add_archive(follow, revision: nil, at: at, status: status)
    capture = archive.captures.create!(method_name: "page", status: status)
    capture.artifacts.create!(role: "metadata", filename: "page.txt", content_type: "text/plain", byte_size: 1, sha256: "a" * 64)
    archive
  end

  test "a page with a text to compare gets a look once a day and no archive of its own" do
    follow = follow_for("https://example.org/story")
    now = Time.current
    last = add_page_archive(follow, at: now - 25.hours)

    assert_no_difference -> { Archive.count } do
      assert_enqueued_with(job: FollowPageJob, args: [ follow, last ]) { assert_nil Follows::Check.call(follow, now: now) }
      assert_no_enqueued_jobs do
        assert_nil Follows::Check.call(follow, now: now + 1.hour)
        assert_nil Follows::Check.call(follow, now: now + 23.hours)
      end
      assert_enqueued_with(job: FollowPageJob) { Follows::Check.call(follow, now: now + 24.hours) }
    end
    assert_equal 1, follow.reload.archives_count
  end

  test "a page whose last archive failed, or has no text, gets a normal archive" do
    failed = follow_for("https://example.org/failed")
    add_page_archive(failed, at: 25.hours.ago, status: "failed")
    without = follow_for("https://example.org/canvas")
    add_archive(without, revision: nil, at: 25.hours.ago).captures.create!(method_name: "page", status: "done")

    [ failed, without ].each { |follow| assert_enqueued_with(job: ArchiveJob) { assert Follows::Check.call(follow) } }
  end

  test "a GitLab repository with the same head gets no new archive, and with a new head it gets one" do
    follow = follow_for("https://gitlab.com/group/project")
    add_archive(follow, at: 3.days.ago)
    now = Time.current

    remote = ->(sha) { Capturers::Subprocess::Result.new(status: Struct.new(:success?).new(true), output: "#{sha}\tHEAD\n") }
    stub_method(Capturers::Subprocess, :run, remote.call(OLD)) do
      assert_no_enqueued_jobs { assert_nil Follows::Check.call(follow) }
    end
    stub_method(Capturers::Subprocess, :run, remote.call(NEW)) do
      assert_nil Follows::Check.call(follow, now: now)
      assert Follows::Check.call(follow, now: now + 30.minutes)
    end
    assert_equal "git:#{NEW}", follow.reload.fingerprint
  end

  # The repository has 2,000 refs, far past Subprocess::OUTPUT_CAP, which holds about 900. This is
  # the acceptance check of #102: a change to one tag of such a repository starts an archive.
  test "with watch all, a new tag gets a new archive, and the same refs get none" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all")
    padding = Array.new(2_000) { |i| "#{OLD}\trefs/heads/#{"b" * 50}-#{i}" }
    # Subprocess.run gives its block every line, and GitRemote#refs reads the refs from there, so
    # the stand-in must do the same. Its result keeps the first OUTPUT_CAP bytes only, as the real
    # one does, so this test fails if anything reads the refs from the result.
    answer = lambda do |*tags|
      lines = [ "#{OLD}\tHEAD", "#{OLD}\trefs/heads/main", *padding, *tags.map { |tag| "#{OLD}\trefs/tags/#{tag}" } ]
      output = lines.join("\n") + "\n"
      lambda do |*_args, &on_line|
        kept = +""
        output.each_line do |line|
          on_line&.call(line)
          kept << line if kept.bytesize < Capturers::Subprocess::OUTPUT_CAP
        end
        Capturers::Subprocess::Result.new(status: Struct.new(:success?).new(true), output: kept)
      end
    end
    now = Time.current
    look = lambda do |at, *tags|
      stub_method(Capturers::Subprocess, :run, answer.call(*tags)) { Follows::Check.call(follow, now: at) }
    end

    assert look.call(now, "v1")
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil look.call(now + 1.day, "v1")
    assert_nil look.call(now + 2.days, "v1", "v2"), "a change waits until the refs are quiet"
    assert_match(/\Arefs:/, follow.pending_fingerprint)
    assert_nil look.call(now + 2.days + 15.minutes, "v1", "v2", "v3"), "another tag starts the quiet time again"
    assert_nil look.call(now + 2.days + 30.minutes, "v1", "v2", "v3")
    assert look.call(now + 2.days + 45.minutes, "v1", "v2", "v3")
    assert_match(/\Arefs:/, follow.fingerprint)
    assert_nil follow.pending_fingerprint
  end

  test "with watch all, a host that gave no answer once does not make the same refs look new" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all", fingerprint: "refs:1")
    add_archive(follow, at: 25.hours.ago)

    assert Follows::Check.call(follow, fingerprint: nil), "the daily archive"
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
    assert_nil follow.pending_fingerprint
    assert_nil Follows::Check.call(follow, fingerprint: "refs:2")
    assert_equal "refs:2", follow.pending_fingerprint
  end

  test "with watch all, a deleted last archive is made again" do
    follow = follow_for("https://gitlab.com/group/project", watch: "all", fingerprint: "refs:1")
    add_archive(follow, at: 2.days.ago)
    add_archive(follow, at: 1.day.ago).destroy!

    follow.reload
    with_env("FOLLOW_QUIET_MINUTES" => "0") { assert Follows::Check.call(follow, fingerprint: "refs:1") }
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
  end

  test "a follow that turns to watch all gets a new archive once" do
    follow = follow_for(REPO, fingerprint: "git:#{OLD}")
    add_archive(follow, at: 1.day.ago)
    Follow.start!(url: REPO, owner: "krater", reference: { "project" => "prj_1" }, watch: "all")
    follow.reload

    with_env("FOLLOW_QUIET_MINUTES" => "0") { assert Follows::Check.call(follow, fingerprint: "refs:1") }
    follow.last_archive.update!(status: "done", revision: OLD)
    assert_nil Follows::Check.call(follow, fingerprint: "refs:1")
  end

  test "a fingerprint from the caller is used as it is" do
    follow = follow_for(REPO)
    add_archive(follow, at: 1.day.ago)

    assert_nil Follows::Check.call(follow, fingerprint: "git:#{OLD}")
    with_env("FOLLOW_QUIET_MINUTES" => "0") { assert Follows::Check.call(follow, fingerprint: "git:#{NEW}") }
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
    with_env("FOLLOW_QUIET_MINUTES" => "0") do
      assert Follows::Check.call(follow, fingerprint: "git:#{NEW}"), "the source changed"
    end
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

  test "a failed huggingface capture is tried again a day later, unless it would fail the same way" do
    { nil => true, "too_large" => false, "not_public" => false }.each do |code, again|
      follow = follow_for("https://huggingface.co/someone/model-#{code || 'broken'}", fingerprint: "git:#{OLD}")
      archive = add_archive(follow, status: "partial", at: 25.hours.ago)
      archive.captures.create!(method_name: "huggingface", status: "failed", error_code: code, position: 0)
      archive.captures.create!(method_name: "git", status: "done", position: 1)

      assert_equal again, Follows::Check.call(follow, fingerprint: "git:#{OLD}").present?, code.inspect
    end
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
    add_archive(follow, status: "queued", revision: nil, at: Archive.stuck_after.ago - 1.minute)

    with_env("FOLLOW_QUIET_MINUTES" => "0", "FOLLOW_MAX_WAIT_HOURS" => "1") do
      assert Follows::Check.call(follow, fingerprint: "git:#{NEW}")
    end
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

  test "a look at a GitHub repository is one API request" do
    api = head(NEW)

    assert_equal "git:#{NEW}", Follows::Fingerprint.for(follow_for(REPO))
    assert_requested api, times: 1
  end

  test "an empty repository has no fingerprint" do
    stub_request(:get, REPO_API).to_return(status: 409, body: JSON.generate(message: "Git Repository is empty."))

    assert_nil Follows::Fingerprint.for(follow_for(REPO))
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
