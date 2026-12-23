require "test_helper"

class Capturers::RefsTest < ActiveSupport::TestCase
  A = "a" * 40
  B = "b" * 40

  test "ls-remote's answer and a refs.txt give the same branches and tags" do
    remote = Capturers::Refs.parse("warning: redirecting\n#{A}\tHEAD\n#{A}\trefs/heads/main\n#{B}\trefs/tags/v1\n#{A}\trefs/tags/v1^{}\n")
    file = Capturers::Refs.parse("HEAD -> refs/heads/main\n#{A} refs/heads/main\n#{B} refs/tags/v1\n")

    assert_equal A, remote.head
    assert_equal({ "main" => A }, remote.branches)
    assert_equal({ "v1" => B }, remote.tags)
    assert_equal [ remote.branches, remote.tags ], [ file.branches, file.tags ]
  end

  test "bot branches, gh-pages, pull requests and other refs stay out" do
    names = %w[heads/gh-pages heads/dependabot/npm/x heads/renovate/x pull/1/head merge-requests/1/head notes/commits]
    refs = Capturers::Refs.parse(names.map { |name| "#{A} refs/#{name}\n" }.join)
    assert_predicate refs, :empty?

    default = Capturers::Refs.parse("HEAD -> refs/heads/gh-pages\n#{A} refs/heads/gh-pages\n#{A} refs/heads/renovate/x\n")
    assert_equal %w[gh-pages], default.branches.keys
    switched = Capturers::Refs.parse("HEAD -> refs/heads/main\n#{A} refs/heads/gh-pages\n#{A} refs/heads/main\n")
    assert_equal({ "main" => A }, switched.changes_since(default).branches_added)
    assert_empty switched.changes_since(default).branches_removed

    kept = Capturers::Refs.parse("#{A} refs/heads/gh-pages-2\n#{A} refs/heads/my/dependabot/x\n#{A} refs/tags/gh-pages\n")
    assert_equal %w[gh-pages-2 my/dependabot/x], kept.branches.keys
    assert_equal %w[gh-pages], kept.tags.keys
  end

  test "the digest does not depend on the order, and HEAD is in it" do
    lines = [ "#{A}\tHEAD\n", "#{A}\trefs/heads/main\n", "#{B}\trefs/heads/x\n" ]
    digest = Capturers::Refs.parse(lines.join).digest

    assert_equal digest, Capturers::Refs.parse(lines.reverse.join).digest
    assert_not_equal digest, Capturers::Refs.parse(lines.join.sub(A, B)).digest
  end

  test "what was added, moved and removed" do
    before = Capturers::Refs.parse("#{A} refs/heads/main\n#{A} refs/heads/old\n#{A} refs/heads/same\n#{A} refs/tags/v1\n")
    after = Capturers::Refs.parse("#{B} refs/heads/main\n#{A} refs/heads/new\n#{A} refs/heads/same\n#{B} refs/tags/v1\n#{A} refs/tags/v2\n")
    changes = after.changes_since(before)

    assert_equal({ branches_added: { "new" => A }, branches_moved: { "main" => [ A, B ] }, branches_removed: { "old" => A },
      tags_added: { "v2" => A }, tags_moved: { "v1" => [ A, B ] }, tags_removed: {} }, changes.to_h)
    assert_not changes.none?
    assert_predicate after.changes_since(after), :none?
  end

  # --- Collector, which bounds what one repository can ask for (#102) ---

  def collect(lines, **limits)
    Capturers::Refs::Collector.new(**limits).tap { |collector| lines.each { |line| collector << line } }
  end

  def branch_lines(count)
    Array.new(count) { |i| "#{A} refs/heads/b#{i}" }
  end

  test "exactly the ref limit is not full, one more is" do
    collector = collect(branch_lines(3), limit: 3)
    assert_not_predicate collector, :full?, "nothing was dropped, so the refs are all of them"
    assert_equal 3, collector.refs.branches.size

    assert_predicate collect(branch_lines(4), limit: 3), :full?
  end

  # The point of the limits: a full collector keeps no more, so one repository cannot fill the
  # worker's memory. Without this, nothing fails when the collector stores past its limit.
  test "a full collector keeps no more refs, by either limit" do
    by_count = collect(branch_lines(1_000), limit: 3)
    assert_predicate by_count, :full?
    assert_operator by_count.refs.branches.size, :<=, 4, "it kept storing past the count limit"
    assert_equal 1_000, by_count.count, "every ref is still counted, so full? cannot go back"

    long = ->(i) { "#{A} refs/heads/#{"n" * 1_000}-#{i}" }
    by_bytes = collect(Array.new(100) { |i| long.call(i) }, byte_limit: 3_000)
    assert_predicate by_bytes, :full?
    assert_operator by_bytes.refs.branches.size, :<=, 3, "it kept storing past the byte limit"
    assert_operator by_bytes.bytes, :<, 5_000, "it kept counting bytes it did not keep"
  end

  # A control character is not a valid ref name, but a hostile host can send one, and File.fnmatch
  # raises on a NUL. That raise would leave the reader thread of Subprocess (#102).
  test "a control character in a name is marked, not raised on" do
    refs = Capturers::Refs.parse("#{A} refs/heads/a\u0000b\n#{A} refs/heads/main\n")

    assert_equal [ "a\uFFFDb", "main" ], refs.branches.keys.sort
    assert_match(/\A\h{64}\z/, refs.digest)
    assert_not_predicate refs, :empty?
  end

  test "a repository past the byte limit of its ref names is full, however few the refs" do
    name = ->(char) { "#{A} refs/heads/#{char * 4_000}" }
    kept = 4_000 + A.bytesize

    # The count alone would let two refs through: git puts no limit on the length of a ref name.
    assert_equal kept, collect([ name.call("n") ], byte_limit: 8_000).bytes
    assert_not_predicate collect([ name.call("n") ], byte_limit: 8_000), :full?
    assert_predicate collect([ name.call("n"), name.call("m") ], byte_limit: 8_000), :full?

    # Exactly the limit is not full, one byte less of room is.
    assert_not_predicate collect([ name.call("n") ], byte_limit: kept), :full?
    assert_predicate collect([ name.call("n") ], byte_limit: kept - 1), :full?
  end

  # The budget is what the collector keeps. A line it reads and drops must not spend it, or a
  # repository of 70,000 annotated tags with 689 KB of names would look too large.
  test "a peel line, a repeated name and a warning spend no budget" do
    tag = "#{A} refs/tags/v1"
    collector = collect([ "warning: #{"w" * 5_000}", tag, tag, "#{B} refs/tags/v1^{}" ], byte_limit: 1_000)

    assert_not_predicate collector, :full?
    assert_equal 1, collector.count
    assert_equal "v1".bytesize + A.bytesize, collector.bytes
    assert_equal({ "v1" => A }, collector.refs.tags)
  end

  # Every line of a pipe comes UTF-8 tagged, so one bad byte makes a regexp on it raise. The
  # collector must not raise: GitRemote reads it in the reader thread of Subprocess (#102).
  test "a name that is not valid UTF-8 is read, not raised on" do
    line = "#{A} refs/heads/caf\xE9".dup.force_encoding(Encoding::UTF_8)

    assert_not_predicate line, :valid_encoding?, "the line is what a pipe gives, not a binary string"
    refs = Capturers::Refs.parse(line)

    assert_equal 1, refs.branches.size
    assert_predicate refs.branches.keys.first, :valid_encoding?
    assert_equal "caf\uFFFD", refs.branches.keys.first
  end

  test "parse has no limit, because the caller already holds the whole text" do
    text = Array.new(10) { |i| "#{A} refs/heads/b#{i}\n" }.join

    assert_equal 10, Capturers::Refs.parse(text).branches.size
    assert_not_predicate Capturers::Refs::Collector.new(limit: nil, byte_limit: nil), :full?
  end
end
