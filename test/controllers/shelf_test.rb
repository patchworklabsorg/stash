require "test_helper"

# The shell of the signed-in pages (shared/_shelf).
class ShelfTest < ActionDispatch::IntegrationTest
  test "each role sees its own places" do
    { viewer: [ "Archives" ], archivist: [ "Archives", "Archive a URL" ], admin: [ "Archives", "Archive a URL", "Admin" ] }.each do |role, places|
      sign_in_as(role)
      get archives_path

      assert_equal places, css_select(".shelf-nav a").map { |link| link.text.strip }, role
      assert_select ".shelf-nav a[aria-current=page]", text: "Archives", count: 1
      assert_select "#account[popover] form[action='#{sign_out_path}']", count: 1
    end
  end

  test "the form and the admin pages light their own place" do
    sign_in_as(:admin)

    { new_archive_path => "Archive a URL", audit_events_path => "Admin", help_path => nil }.each do |path, place|
      get path
      assert_equal [ place ].compact, css_select(".shelf-nav a[aria-current=page]").map { |link| link.text.strip }, path
    end
  end

  test "a page without a session has no places and no account" do
    post dev_sign_in_path, params: { sub: "PWLNOROLE001", name: "Nora", roles: [] }

    assert_response :forbidden
    assert_select ".shelf-nav, #account", count: 0
  end
end
