require "test_helper"

class HelpControllerTest < ActionDispatch::IntegrationTest
  test "signed out goes to sign-in" do
    get help_path

    assert_redirected_to sign_in_path
  end

  test "a viewer gets 403, because the bookmarklet opens a form for archivists" do
    sign_in_as(:viewer)

    get help_path

    assert_response :forbidden
  end

  test "an archivist gets a bookmarklet that opens the form of this deployment" do
    sign_in_as(:archivist)

    get help_path

    assert_response :success
    assert_select "a", text: "Save to Stash" do |links|
      assert_equal "javascript:void window.open('#{new_archive_url}?url='+encodeURIComponent(location.href),'_blank','noopener')",
        links.sole["href"]
    end
  end
end
