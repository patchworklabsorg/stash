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
end
