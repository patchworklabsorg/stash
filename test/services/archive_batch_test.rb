require "test_helper"

class ArchiveBatchTest < ActiveJob::TestCase
  test "a row that the database refuses does not stop the others" do
    # Valid at 2048 characters, but its normalized form is past the size limit of an index row.
    random = Random.new(1)
    long = "https://example.org/?q=#{Array.new(2000) { [ *"a".."z", *"A".."Z", *"0".."9", *"!,:/@".chars * 3 ].sample(random: random) }.join}"

    batch = ArchiveBatch.new([ "https://example.org/1", long, "https://example.org/2" ]).call

    assert_equal %w[https://example.org/1 https://example.org/2], batch.made.map(&:url)
    assert_equal 2, Archive.count
    assert_equal [ [ long, [ "is too long to store" ] ] ], batch.refused.map { |archive| [ archive.url, archive.errors[:url] ] }
    assert_enqueued_jobs 2, only: ArchiveJob
  end

  test "no archive stays when its job cannot be enqueued" do
    stub_method(ArchiveJob, :set, ->(*) { raise "the queue is down" }) do
      assert_raises(RuntimeError) { ArchiveBatch.new([ "https://example.org/1", "https://example.org/2" ]).call }
    end

    assert_equal 0, Archive.count
  end
end

# Two requests at the same time need two connections, so this runs without the test transaction.
class ArchiveBatchRaceTest < ActiveJob::TestCase
  self.use_transactional_tests = false
  teardown { Archive.delete_all }

  test "two clicks at the same time make one set of archives" do
    lines = [ "https://race.example/1", "https://race.example/2" ]
    batches = Array.new(2) { ArchiveBatch.new(lines, attributes: { requested_by_sub: "PWLARCHIV001" }) }
    # Each request saves some time after it looks for recent archives, so without the lock both
    # look before either one saves.
    batches.each do |batch|
      batch.define_singleton_method(:latest_archives) { |archives| super(archives).tap { sleep 0.5 } }
    end

    batches.map { |batch| Thread.new { Rails.application.executor.wrap { batch.call } } }.each(&:join)

    assert_equal 2, Archive.count
    assert_equal [ 0, 2 ], batches.map { |batch| batch.made.size }.sort
    assert_equal [ 0, 2 ], batches.map { |batch| batch.recent.size }.sort
  end
end
