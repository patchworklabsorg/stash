require "test_helper"

class TextDiffTest < ActiveSupport::TestCase
  def rows(before, after)
    TextDiff.new(before, after).rows.map { |row| [ row.kind, row.text ] }
  end

  test "names the removed, added and equal lines" do
    assert_equal [ [ :same, "a" ], [ :removed, "b" ], [ :added, "c" ], [ :same, "d" ] ], rows("a\nb\nd", "a\nc\nd")
  end

  test "marks the equal lines that it leaves out" do
    before = (1..30).map { |n| "line #{n}" }
    after = before.dup.tap { |lines| lines[19] = "changed" }
    result = rows(before.join("\n"), after.join("\n"))

    assert_equal [ :gap, "" ], result.first
    assert_includes result, [ :removed, "line 20" ]
    assert_includes result, [ :added, "changed" ]
    assert_equal 9, result.size
  end

  test "text that differs in blank lines and spaces only is the same" do
    assert TextDiff.new("a  b\n\nc", " a b\nc\n").same?
  end

  test "text that looks like a diff stays text" do
    assert_equal [ [ :removed, "-- a" ], [ :added, "@@ -1 +1 @@" ], [ :added, "++ b" ] ], rows("-- a", "@@ -1 +1 @@\n++ b")
  end

  test "text in other scripts, as Active Storage gives it, is compared as it is" do
    assert_equal [ [ :removed, "東京は晴れ" ], [ :added, "大阪は曇り" ] ], rows("東京は晴れ".b, "大阪は曇り".b)
  end

  test "a very long text is cut, and the diff says so" do
    long = Array.new(TextDiff::MAX_LINES + 5, "line")
    diff = TextDiff.new(long.join("\n"), (long + [ "changed" ]).join("\n"))
    assert diff.same?
    assert diff.cut?
    assert_not TextDiff.new("a", "b").cut?
  end

  test "a text that the capture cut counts as cut" do
    text = "same\n#{PageText::CUT_MARK}"
    diff = TextDiff.new(text.b, text.b)
    assert diff.same?
    assert diff.cut?
  end

  test "starts no egress proxy" do
    stub_method(Capturers::EgressProxy, :env, -> { flunk "diff needs no network" }) { assert_equal 2, TextDiff.new("a", "b").rows.size }
  end

  test "shows a limited number of rows" do
    diff = TextDiff.new((1..3000).map { |n| "old #{n}" }.join("\n"), (1..3000).map { |n| "new #{n}" }.join("\n"))
    assert_equal TextDiff::MAX_ROWS, diff.rows.size
    assert diff.truncated?
  end

  test "a diff that fails raises" do
    failed = Capturers::Subprocess::Result.new(status: Struct.new(:exitstatus).new(2), output: "")
    stub_method(Capturers::Subprocess, :run, failed) do
      assert_raises(Capturers::ToolFailed) { TextDiff.new("a", "b") }
    end
  end
end
