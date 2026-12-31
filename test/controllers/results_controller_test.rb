require "test_helper"

# The results that a patch app keeps for its staff (ResultRecord): only an admin finds and opens them.
class ResultsControllerTest < ActionDispatch::IntegrationTest
  APP_PAGE = "https://krater.example.org/admin/archives/1".freeze

  def create_record(project: "prj_1", title: "Secret rover", files: 2)
    ResultRecord.store!(client_id: "krater", project: project, url: APP_PAGE, reference: { "project_title" => title, "team" => "PWLTEAM00001" },
      files: Array.new(files) { |n| { "name" => format("jobs/1/outputs/part-%04d.pt", n), "size_bytes" => 1024, "sha256" => "a" * 64 } }).first
  end

  test "a viewer and an archivist cannot see, find or open a record" do
    record = create_record
    create_archive(url: "https://example.org/rover")

    %i[viewer archivist].each do |role|
      sign_in_as(role)

      get results_path
      assert_response :forbidden
      [ record.to_param, record.public_id, "res_nope" ].each do |id|
        get result_path(id)
        assert_response :forbidden, "#{role} #{id}"
        assert_not_includes response.body, "Secret rover"
      end

      [ archives_path, archives_path(q: "rover"), archives_path(q: "prj_1") ].each do |path|
        get path
        assert_response :success
        assert_no_match(/staff-only|Secret rover|#{record.encoded_id}/, response.body, "#{role} #{path}")
        assert_select "a[href^='#{results_path}']", count: 0
      end

      # The same answer as for a project that nothing names.
      get project_path(app: "krater", project: "prj_1")
      assert_response :not_found
    end
  end

  test "signed out goes to sign-in" do
    get result_path(create_record)
    assert_redirected_to sign_in_path
    get results_path
    assert_redirected_to sign_in_path
  end

  test "an admin opens a record, with the link to the app and each file" do
    record = create_record
    sign_in_as(:admin)

    get result_path(record)

    assert_response :success
    assert_select "h1", text: "Secret rover"
    assert_select "a[href='#{APP_PAGE}']", count: 1
    assert_select "a[href='#{project_path(app: "krater", project: "prj_1")}']", count: 1
    assert_select "section[aria-labelledby=files] tbody tr", count: 2
    assert_select "section[aria-labelledby=files] td", text: "a" * 64, count: 2
  end

  test "a raw UUID and an unknown id are 404 for an admin" do
    record = create_record
    sign_in_as(:admin)

    [ record.id, "nope" ].each do |id|
      get result_path(id)
      assert_response :not_found
    end
  end

  test "a long list of files has pages" do
    record = create_record(files: 101)
    sign_in_as(:admin)

    get result_path(record)
    assert_select "section[aria-labelledby=files] tbody tr", count: 100
    assert_select "nav[aria-label=Pages] a", text: "Next", count: 1
    get result_path(record, page: 2)
    assert_select "section[aria-labelledby=files] tbody tr", count: 1
  end

  test "a page past the end, or too large for the database, says so" do
    record = create_record
    sign_in_as(:admin)

    [ 4, "99999999999999999999" ].each do |page|
      get results_path(page: page)
      assert_response :success
      assert_includes response.body, "Nothing on this page"
      assert_not_includes response.body, "No results yet"

      get result_path(record, page: page)
      assert_response :success
      assert_includes response.body, "No files on this page."
    end
  end

  test "an admin finds a record in the list, by search and from the archive list" do
    record = create_record
    create_record(project: "prj_2", title: "Boat")
    sign_in_as(:admin)

    get results_path
    assert_select "tbody tr", count: 2
    [ "rover", "prj_1", "PWLTEAM00001" ].each do |q|
      get results_path(q: q)
      assert_select "tbody a[href='#{result_path(record)}']", { count: 1 }, q
    end
    get results_path(q: "100%")
    assert_select "tbody tr", count: 0

    get archives_path(q: "rover")
    assert_select "a[href='#{results_path(q: "rover")}']", text: "1 staff-only result"
    get archives_path(q: "rover", kind: "repo")
    assert_select "a[href^='#{results_path}?']", count: 0
  end

  test "the project page shows the record to an admin only, next to the archives" do
    record = create_record
    sign_in_as(:admin)
    get project_path(app: "krater", project: "prj_1")
    assert_response :success
    assert_select "a[href='#{result_path(record)}']", count: 1
    assert_select "a", text: "Add a URL", count: 0
    get project_path(app: "quilt", project: "prj_1")
    assert_response :not_found

    create_archive(client_id: "krater", reference: { "project" => "prj_1" })
    sign_in_as(:viewer)
    get project_path(app: "krater", project: "prj_1")
    assert_response :success
    assert_select "#results", count: 0
    assert_not_includes response.body, record.encoded_id
  end
end
