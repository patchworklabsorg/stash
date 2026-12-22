require "test_helper"

class FollowTest < ActiveSupport::TestCase
  URL = "https://github.com/someone/project".freeze

  test "a follow starts with the default end time and its first look one interval later" do
    now = Time.current
    follow, created = Follow.start!(url: URL, owner: "krater", reference: { "project" => "prj_1" }, now: now)

    assert created
    assert follow.active?
    assert_equal "active", follow.state
    assert_in_delta now + 90.days, follow.ends_at, 1
    assert_in_delta now + 15.minutes, follow.next_check_at, 1
    assert_equal "prj_1", follow.reference_key
    assert_match(/\Afol_/, follow.public_id)
  end

  test "starting the same follow again renews it, and starts a stopped one again" do
    follow, = Follow.start!(url: URL, owner: "krater", reference: { "project" => "prj_1" })
    follow.stop!("requested")
    follow.update!(pending_fingerprint: "git:abc", pending_at: 1.month.ago, first_change_at: 1.month.ago)

    again, created = Follow.start!(url: "#{URL}/", owner: "krater", reference: { "project" => "prj_1" }, ends_at: 10.days.from_now)

    assert_not created
    assert_equal follow.id, again.id
    assert again.active?
    assert_nil again.stop_reason
    assert_nil again.pending_fingerprint
    assert_nil again.first_change_at
    assert_in_delta 10.days.from_now, again.ends_at, 2
  end

  test "each owner and each project gets its own follow of a URL" do
    a, = Follow.start!(url: URL, owner: "krater", reference: { "project" => "prj_1" })
    b, = Follow.start!(url: URL, owner: "krater", reference: { "project" => "prj_2" })
    c, = Follow.start!(url: URL, owner: Follow::STASH_OWNER)

    assert_equal 3, [ a.id, b.id, c.id ].uniq.size
  end

  test "a follow stopped at the archive limit stays stopped when it is renewed" do
    follow, = Follow.start!(url: URL, owner: "krater")
    follow.stop!("archive_limit")

    again, = Follow.start!(url: URL, owner: "krater", ends_at: 10.days.from_now)

    assert_equal "archive_limit", again.stop_reason
    assert_not again.active?
  end

  test "a renewal checks the end time even when it did not change" do
    follow, = Follow.start!(url: URL, owner: "krater")
    follow.update_columns(ends_at: 1.minute.ago)

    assert_raises(ActiveRecord::RecordInvalid) { Follow.start!(url: URL, owner: "krater", ends_at: follow.ends_at) }
  end

  test "a number names a project too" do
    assert_equal "123", Follow.reference_key_from({ "project" => 123 })
    assert_equal "", Follow.reference_key_from({ "project" => { "id" => 1 } })
  end

  test "the end time must be in the future and within the limit" do
    assert_raises(ActiveRecord::RecordInvalid) { Follow.start!(url: URL, owner: "krater", ends_at: 1.minute.ago) }
    assert_raises(ActiveRecord::RecordInvalid) { Follow.start!(url: URL, owner: "krater", ends_at: 400.days.from_now) }
    with_env("FOLLOW_MAX_DAYS" => "500") do
      assert Follow.start!(url: URL, owner: "krater", ends_at: 400.days.from_now).first.persisted?
    end
  end

  test "a private address cannot be followed" do
    assert_raises(ActiveRecord::RecordInvalid) { Follow.start!(url: "http://localhost/x", owner: "krater") }
    assert_raises(ActiveRecord::RecordInvalid) { Follow.start!(url: "ftp://example.org/x", owner: "krater") }
  end

  test "a stop is kept once, with its reason" do
    follow, = Follow.start!(url: URL, owner: "krater")
    follow.stop!("ended")
    follow.stop!("requested")

    assert_equal "ended", follow.reload.stop_reason
    assert_equal "ended", follow.state
  end

  test "only a GitHub repository has a github_repo" do
    assert_equal %w[someone project], Follow.new(url: "#{URL}/tree/main").github_repo
    assert_nil Follow.new(url: "https://github.com/someone").github_repo
    assert_nil Follow.new(url: "https://example.org/page").github_repo
  end
end
