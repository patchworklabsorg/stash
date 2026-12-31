require "test_helper"

# The page of one project of one app, and the project field of the "Archive a URL" form.
class ProjectsControllerTest < ActionDispatch::IntegrationTest
  REPO = "https://github.com/someone/project".freeze
  SITE = "https://example.org/demo".freeze

  test "the screenshot of an error page does not replace the one of an earlier good copy" do
    archive = create_project_archive(SITE)
    good, error_page = [ 1, 2 ].map { |attempt| add_screenshot(archive, attempt: attempt) }
    error_page.capture.update!(status: "failed", error_code: "not_found")
    sign_in_as(:viewer)

    get project_path(app: "krater", project: "prj_1")
    assert_select "img[src='#{artifact_path(good)}']"
    assert_select "img[src='#{artifact_path(error_page)}']", count: 0
  end

  test "after a rerun, the timeline shows the screenshot of the newest attempt" do
    archive = create_project_archive(SITE)
    old, new = [ 1, 2 ].map { |attempt| add_screenshot(archive, attempt: attempt) }
    sign_in_as(:viewer)

    get project_path(app: "krater", project: "prj_1")

    assert_select "img[src='#{artifact_path(new)}']", count: 1
    assert_select "img[src='#{artifact_path(old)}']", count: 0
  end

  test "the pager shows only where it leads to a page" do
    Follow.start!(url: REPO, owner: "krater", reference: { "project" => "prj_1" })
    sign_in_as(:viewer)

    get project_path(app: "krater", project: "prj_1")
    assert_response :success
    assert_select "nav[aria-label=Pages]", count: 0

    get project_path(app: "krater", project: "prj_1", page: 9)
    assert_select "nav[aria-label=Pages] a", count: 1, text: "First page"
    assert_select "nav[aria-label=Pages] a[href='?app=krater&project=prj_1']"
  end

  test "a viewer sees every URL of the project, its follow and one timeline" do
    create_project_archive(REPO, revision: "a" * 40, created_at: 3.days.ago)
    site = create_project_archive(SITE, created_at: 2.days.ago)
    artifact = add_screenshot(site)
    create_project_archive(REPO, revision: "b" * 40, created_at: 1.day.ago)
    Follow.start!(url: REPO, owner: "krater", reference: { "project" => "prj_1" })
    Follow.start!(url: "https://example.org/later", owner: "krater", reference: { "project" => "prj_1" })
    sign_in_as(:viewer)

    get project_path(app: "krater", project: "prj_1")

    assert_response :success
    assert_select "section[aria-labelledby=urls] tbody tr", count: 3
    assert_select "section[aria-labelledby=urls] a[href='#{timeline_archives_path(url: REPO)}']", count: 1
    assert_select "section[aria-labelledby=urls] tbody tr", text: %r{example.org/later.*none yet.*active}m
    assert_select "section[aria-labelledby=timeline] tbody tr", count: 3
    assert_select "a[href='#{REPO}/compare/#{"a" * 40}...#{"b" * 40}']", text: "changes", count: 1
    assert_select "img[src='#{artifact_path(artifact)}']", count: 1
    assert_select "a", text: "Add a URL", count: 0
  end

  test "signed out goes to sign-in, and a person with no role is refused" do
    create_project_archive(REPO)

    get project_path(app: "krater", project: "prj_1")
    assert_redirected_to sign_in_path

    sign_in_as
    get project_path(app: "krater", project: "prj_1")
    assert_redirected_to sign_in_path
  end

  test "two apps with the same project id get separate pages" do
    create_project_archive(REPO)
    create_project_archive(SITE, client_id: "other-app")
    create_project_archive("https://example.org/by-hand", client_id: nil)
    Follow.start!(url: "https://example.org/followed", owner: "other-app", reference: { "project" => "prj_1" })
    sign_in_as(:viewer)

    { "krater" => [ REPO ], "other-app" => [ SITE, "https://example.org/followed" ],
      Follow::STASH_OWNER => [ "https://example.org/by-hand" ] }.each do |app, urls|
      get project_path(app: app, project: "prj_1")
      assert_response :success
      assert_equal urls, css_select("section[aria-labelledby=urls] tbody tr td:first-child").map { |cell| cell.text.strip }
    end
  end

  test "a project that nothing names is a 404" do
    create_project_archive(REPO)
    sign_in_as(:viewer)

    [ { app: "krater", project: "prj_2" }, { app: "nobody", project: "prj_1" }, { app: "krater" }, {} ].each do |query|
      get project_path(query)
      assert_response :not_found, query.inspect
    end
  end

  test "the changes link works when the archive before is on the next page" do
    create_project_archive(REPO, revision: "a" * 40, created_at: 3.days.ago)
    create_project_archive(REPO, revision: "b" * 40, created_at: 2.days.ago)
    50.times { |n| create_project_archive("#{SITE}/#{n}", created_at: 4.days.ago) }
    49.times { |n| create_project_archive("#{SITE}/#{n}", created_at: 1.day.ago) }
    sign_in_as(:viewer)

    get project_path(app: "krater", project: "prj_1")

    assert_select "section[aria-labelledby=timeline] tbody tr", count: 50
    assert_select "a", text: "changes", count: 1
    assert_select "section[aria-labelledby=urls] tbody tr", count: 51
  end

  test "the archive page and the timeline page link to the project page" do
    archive = create_project_archive(REPO)
    path = project_path(app: "krater", project: "prj_1")
    sign_in_as(:viewer)

    get archive_path(archive)
    assert_select "a[href='#{path}']", count: 1
    get timeline_archives_path(url: REPO)
    assert_select "a[href='#{path}']", count: 1

    get archive_path(create_archive(url: SITE))
    assert_select "a[href^='/projects']", count: 0
  end

  test "an archivist adds a URL to an app's project" do
    create_project_archive(REPO)
    sign_in_as(:archivist, sub: "PWLARCHIV001")

    get project_path(app: "krater", project: "prj_1")
    assert_select "a[href='#{new_archive_path(app: "krater", project: "prj_1")}']", count: 1
    get new_archive_path(app: "krater", project: "prj_1")
    assert_select "input[name='archive[project]'][value=prj_1]", count: 1
    assert_select "select[name='archive[app]'] option[selected][value=krater]", count: 1

    post archives_path, params: { archive: { url: SITE, project: " prj_1 ", app: "krater" } }

    archive = Archive.find_by!(url: SITE)
    assert_equal [ "krater", { "project" => "prj_1" }, "PWLARCHIV001" ], [ archive.client_id, archive.reference, archive.requested_by_sub ]
    get project_path(app: "krater", project: "prj_1")
    assert_equal %w[person request], css_select("section[aria-labelledby=timeline] tbody td:last-child").map { |cell| cell.text.strip }
    get project_path(app: "krater", project: "prj_1", page: 9)
    assert_includes response.body, "No archives on this page."
    get timeline_archives_path(url: SITE)
    assert_select "td", text: "person", count: 1
  end

  test "a project without an app belongs to Stash, and an app without a project is ignored" do
    create_project_archive(REPO)
    sign_in_as(:archivist)

    post archives_path, params: { archive: { url: SITE, project: "prj_1", app: "" } }
    archive = Archive.find_by!(url: SITE)
    assert_nil archive.client_id
    assert_equal Project.new(app: "stash", id: "prj_1"), Project.of(archive)

    post archives_path, params: { archive: { url: "#{SITE}/2", project: "", app: "krater" } }
    archive = Archive.find_by!(url: "#{SITE}/2")
    assert_nil archive.client_id
    assert_equal({}, archive.reference)
  end

  test "the form refuses an app that never sent a project, and keeps the project after an error" do
    create_project_archive(REPO)
    sign_in_as(:archivist)

    assert_no_difference("Archive.count") do
      post archives_path, params: { archive: { url: SITE, project: "prj_1", app: "typo" } }
      assert_response :bad_request

      post archives_path, params: { archive: { url: "ftp://example.org", project: "prj_1", app: "krater" } }
      assert_response :unprocessable_content
    end
    assert_select "input[name='archive[project]'][value=prj_1]", count: 1
    assert_select "select[name='archive[app]'] option[selected][value=krater]", count: 1
  end

  private

  def create_project_archive(url, client_id: "krater", **attributes)
    create_archive(url: url, client_id: client_id, reference: { "project" => "prj_1" }, **attributes)
  end

  def add_screenshot(archive, attempt: 1)
    archive.captures.create!(method_name: "page", status: "done", position: attempt, attempt: attempt)
      .artifacts.create!(role: "screenshot", filename: "page.png", content_type: "image/png", sha256: "0" * 64)
  end
end
