require "test_helper"

# Two archives of one page side by side, and the link to that page on the timeline.
class ArchiveComparisonTest < ActionDispatch::IntegrationTest
  URL = "https://example.org/story".freeze

  def page_archive(text, at:, url: URL, status: "done")
    archive = create_archive_with_captures({ "page" => status }, url: url)
    archive.update_columns(created_at: at)
    capture = archive.captures.first
    capture.update_columns(created_at: at, finished_at: at)
    add_file(capture, "screenshot", "page.png", "image/png", "png")
    add_file(capture, "metadata", "page.txt", "text/plain", text) if text
    archive
  end

  def add_file(capture, role, name, type, body)
    artifact = capture.artifacts.create!(role: role, filename: name, content_type: type, byte_size: body.bytesize,
      sha256: Digest::SHA256.hexdigest(body))
    artifact.file.attach(io: StringIO.new(body), filename: name, content_type: type)
  end

  setup do
    @old = page_archive("Our project\nVersion one", at: 2.days.ago)
    @new = page_archive("Our project\nVersion two", at: 1.day.ago)
  end

  test "signed out goes to sign-in, and a person with no role gets 403" do
    get compare_archive_path(@new, with: @old)
    assert_redirected_to sign_in_path

    post dev_sign_in_path, params: { sub: "PWLNOROLE001", name: "No Role", roles: [ "" ] }
    get compare_archive_path(@new, with: @old)
    assert_not_equal 200, response.status
  end

  test "a viewer sees the two screenshots and the difference, the older archive first" do
    sign_in_as(:viewer)
    [ [ @new, @old ], [ @old, @new ] ].each do |archive, other|
      get compare_archive_path(archive, with: other)

      assert_response :success
      sources = css_select("img").map { |img| img["src"] }
      assert_equal [ @old, @new ].map { |a| artifact_path(a.artifacts.find_by!(role: "screenshot")) }, sources
      assert_select "del", text: "Version one"
      assert_select "ins", text: "Version two"
    end
  end

  test "archived text is escaped" do
    hostile = page_archive("<script>alert(1)</script><img src=x onerror=alert(2)>", at: 1.hour.ago)
    sign_in_as(:viewer)
    get compare_archive_path(hostile, with: @new)

    assert_response :success
    assert_select "ins", text: "<script>alert(1)</script><img src=x onerror=alert(2)>"
    assert_select "ins *", count: 0
    assert_not_includes response.body, "<script>alert(1)"
  end

  test "says when the text is the same, when there is none, and when the comparison fails" do
    same = page_archive("Our  project\n\nVersion two", at: 3.hours.ago)
    without = page_archive(nil, at: 2.hours.ago)
    sign_in_as(:viewer)

    get compare_archive_path(same, with: @new)
    assert_includes response.body, "The text is the same in both archives."

    get compare_archive_path(without, with: @new)
    assert_response :success
    assert_includes response.body, "has no stored text"

    stub_method(TextDiff, :new, ->(*) { raise Capturers::Timeout, "slow" }) { get compare_archive_path(@new, with: @old) }
    assert_response :success
    assert_includes response.body, "could not compare the two texts"
  end

  test "a missing file costs the text and not the page" do
    @old.artifacts.find_by!(filename: "page.txt").file.blob.then { |blob| blob.service.delete(blob.key) }
    sign_in_as(:viewer)
    get compare_archive_path(@new, with: @old)

    assert_response :success
    assert_select "img", count: 2
    assert_includes response.body, "could not compare the two texts"
  end

  test "text in other scripts is shown as it is" do
    tokyo = page_archive("東京は晴れ", at: 3.hours.ago)
    osaka = page_archive("大阪は曇り", at: 2.hours.ago)
    sign_in_as(:viewer)
    get compare_archive_path(osaka, with: tokyo)

    assert_select "del", text: "東京は晴れ"
    assert_select "ins", text: "大阪は曇り"
  end

  test "a rerun that failed hides nothing, and one that worked makes the old archive the newer copy" do
    @old.captures.create!(method_name: "page", attempt: 2, status: "failed", finished_at: 1.hour.ago)
    sign_in_as(:viewer)
    get compare_archive_path(@new, with: @old)
    assert_select "del", text: "Version one"

    rerun = @old.captures.create!(method_name: "page", attempt: 3, status: "done", finished_at: 1.minute.ago)
    add_file(rerun, "metadata", "page.txt", "text/plain", "Our project\nVersion three")
    get compare_archive_path(@new, with: @old)
    assert_select "del", text: "Version two"
    assert_select "ins", text: "Version three"

    get timeline_archives_path(url: URL)
    links = css_select("a").select { |link| link.text.include?("Compare with the one before") }
    assert_equal [ compare_archive_path(@old, with: @new) ], links.map { |link| link["href"] }
  end

  test "only two archives of one URL compare" do
    other = page_archive("Other", at: 1.day.ago, url: "https://example.org/other")
    sign_in_as(:viewer)

    [ other, @new, @old.id, "arc_missing", nil ].each do |with|
      get compare_archive_path(@new, with: with)
      assert_response :not_found
    end
  end

  test "the timeline links each page archive to the one before it that has a page" do
    page_archive(nil, at: 36.hours.ago, status: "failed")
    sign_in_as(:viewer)
    get timeline_archives_path(url: URL)

    assert_response :success
    links = css_select("a").select { |link| link.text.include?("Compare with the one before") }
    assert_equal [ compare_archive_path(@new, with: @old) ], links.map { |link| link["href"] }
  end
end
