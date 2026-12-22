require "test_helper"
require "support/fake_weave"

class FollowsJobTest < ActiveJob::TestCase
  include FakeWeave

  test "each follow that is due gets a look; the others wait" do
    due, = Follow.start!(url: "https://example.org/due", owner: "krater")
    later, = Follow.start!(url: "https://example.org/later", owner: "krater")
    due.update!(next_check_at: 1.minute.ago)
    stopped, = Follow.start!(url: "https://example.org/stopped", owner: "krater")
    stopped.update!(next_check_at: 1.minute.ago)
    stopped.stop!("requested")

    FollowsJob.perform_now

    assert_equal 1, due.reload.archives_count
    assert_equal 0, later.reload.archives_count
    assert_nil stopped.reload.last_checked_at
  end

  test "a follow that raises waits for the next interval, and the others still run" do
    bad, = Follow.start!(url: "https://example.org/bad", owner: "krater")
    good, = Follow.start!(url: "https://example.org/good", owner: "krater")
    [ bad, good ].each { |f| f.update!(next_check_at: 1.minute.ago) }
    check = Follows::Check.method(:call)
    # stub_method passes the keywords on as a hash.
    raiser = ->(follow, options) { follow.id == bad.id ? raise("boom") : check.call(follow, **options) }

    stub_method(Follows::Check, :call, raiser) { FollowsJob.perform_now }

    assert bad.reload.next_check_at > Time.current
    assert_equal 1, good.reload.archives_count
  end

  test "a follow whose watch changed while its fingerprint was read stays due" do
    follow, = Follow.start!(url: "https://gitlab.com/group/project", owner: "krater", watch: "all")
    follow.update!(next_check_at: 1.minute.ago)
    renew = ->(_follow) { Follow.where(id: follow.id).update_all(watch: "default") && "refs:1" }

    stub_method(Follows::Fingerprint, :for, renew) { FollowsJob.perform_now }

    assert_equal 0, follow.reload.archives_count
    assert_includes Follow.due, follow
  end

  test "a low rate limit delays the looks at GitHub and changes nothing else of the follow" do
    freeze_time
    api = stub_request(:get, %r{\Ahttps://api.github.com/repos/someone/}).to_return(
      status: 200, body: JSON.generate([ { sha: "a" * 40 } ]),
      headers: { "X-RateLimit-Limit" => "5000", "X-RateLimit-Remaining" => "900", "X-RateLimit-Reset" => 40.minutes.from_now.to_i.to_s }
    )
    follows = %w[one two].map { |name| Follow.start!(url: "https://github.com/someone/#{name}", owner: "krater").first }
    page = Follow.start!(url: "https://example.org/page", owner: "krater").first
    [ *follows, page ].each_with_index { |follow, i| follow.update!(next_check_at: (3 - i).minutes.ago) }

    with_memory_cache { FollowsJob.perform_now }

    assert_requested api, times: 1
    first, second = follows.map(&:reload)
    assert_equal 1, first.archives_count, "the answer that came with the low limit still counts"
    assert_equal 0, second.archives_count
    assert second.active?
    assert_nil second.last_checked_at
    assert_equal 40.minutes.from_now, second.next_check_at
    assert_equal 1, page.reload.archives_count, "a source outside GitHub does not wait"
  end

  test "a run starts no new look after its time budget, and the follows that are left stay due" do
    first, = Follow.start!(url: "https://example.org/first", owner: "krater")
    second, = Follow.start!(url: "https://example.org/second", owner: "krater")
    first.update!(next_check_at: 2.minutes.ago)
    second.update!(next_check_at: 1.minute.ago)
    slow = ->(_follow) { travel(FollowsJob::RUN_BUDGET + 1.second) && nil }

    stub_method(Follows::Fingerprint, :for, slow) { FollowsJob.perform_now }

    assert_equal 1, first.reload.archives_count
    assert_nil second.reload.last_checked_at
    assert_includes Follow.due, second
  end
end
