require "test_helper"

# The ⌘K command bar (shared/_command_bar).
class CommandBarTest < ActionDispatch::IntegrationTest
  test "each role gets the pages that it can open" do
    viewer = [ "Archives" ]
    archivist = [ "Archives", "Archive a URL", "Save from the browser" ]
    admin = archivist + [ "Status", "Results", "Audit log", "Events", "Jobs" ]

    { viewer:, archivist:, admin: }.each do |role, pages|
      sign_in_as(role)
      get archives_path

      assert_equal pages, css_select(".cmdk-item[data-page]").map { |item| item.text.strip }, role
      assert_select ".shelf [data-command-bar-trigger]", count: 1

      css_select(".cmdk-item[data-page]").map { |item| item["data-href"] }.each do |href|
        get href
        assert_includes [ 200, 302 ], response.status, "#{role} #{href}"
      end
    end
  end

  test "a page without a session has no command bar" do
    get sign_in_path(manual: 1)

    assert_select ".cmdk, [data-command-bar-trigger]", count: 0
  end
end
