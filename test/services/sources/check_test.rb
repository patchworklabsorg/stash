require "test_helper"

# Sources::Check: what one answer of Sources::Look changes. The look itself is stubbed.
class Sources::CheckTest < ActiveSupport::TestCase
  setup do
    freeze_time
    @archive = create_archive
  end

  # One look with `answer`, `after` the look before it. Returns the archive as stored.
  def look(answer, after: 7.days)
    travel after
    stub_method(Sources::Look, :call, ->(_url) { answer }) { Sources::Check.call(@archive.reload) }
    @archive.reload
  end

  test "live counts at once and sets the time" do
    look("live")

    assert_equal "live", @archive.source_state
    assert_equal Time.current, @archive.source_checked_at
    assert_equal 7.days.from_now, @archive.source_next_check_at
  end

  test "gone and not public need two looks in a row" do
    %w[gone not_public].each do |answer|
      look("live")
      seen = @archive.source_checked_at

      look(answer)
      assert_equal "live", @archive.source_state
      assert_equal seen, @archive.source_checked_at
      assert_not @archive.original_lost?

      look(answer)
      assert_equal answer, @archive.source_state
      assert_equal Time.current, @archive.source_checked_at
      assert_predicate @archive, :original_lost?
    end
  end

  test "another answer or no answer between two gone looks starts the count again" do
    [ "live", "not_public", nil ].each do |between|
      look("live")
      look("gone")
      look(between)
      look("gone")

      assert_equal "live", @archive.source_state, between.inspect
    end
  end

  test "a look with no answer keeps the state and its time" do
    look("live")
    seen = @archive.source_checked_at
    look(nil)

    assert_equal [ "live", seen ], [ @archive.source_state, @archive.source_checked_at ]
    assert_equal 7.days.from_now, @archive.source_next_check_at
  end

  test "a source that comes back is live at once" do
    2.times { look("gone") }
    assert_equal "gone", @archive.source_state

    assert_equal "live", look("live").source_state
  end

  test "a state older than 90 days waits 30 days, and a first gone look goes back to a week" do
    look("live")
    look("live", after: 91.days)
    assert_equal 30.days.from_now, @archive.source_next_check_at

    look("gone", after: 30.days)
    assert_equal 7.days.from_now, @archive.source_next_check_at
  end

  test "a look keeps what a capture recorded while it ran, and an archive deleted meanwhile is fine" do
    2.times { look("gone") }
    during = lambda do |_url|
      Sources::Check.captured(Capture.new(archive: @archive, method_name: "git"))
      nil
    end
    stub_method(Sources::Look, :call, during) { Sources::Check.call(Archive.find(@archive.id)) }
    assert_equal "live", @archive.reload.source_state

    stub_method(Sources::Look, :call, ->(_url) { Archive.find(@archive.id).destroy! && "live" }) do
      assert_nothing_raised { Sources::Check.call(@archive) }
    end
  end

  test "a source that never answered is tried again each week, however old its archive is" do
    @archive.update!(created_at: 1.year.ago)
    look(nil)

    assert_equal 7.days.from_now, @archive.source_next_check_at
  end

  test "every archive of the URL gets the state, and their updated_at stays" do
    other = create_archive(url: "https://example.org/project/?utm_source=x")
    unrelated = create_archive(url: "https://example.org/other")
    before = other.reload.updated_at
    2.times { look("gone") }

    assert_equal "gone", other.reload.source_state
    assert_equal before, other.updated_at
    assert_equal "unknown", unrelated.reload.source_state

    newer = create_archive
    assert_equal "gone", newer.source_state
    assert_equal 7.days.from_now, newer.source_next_check_at
  end
end
