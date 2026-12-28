require "test_helper"
require "support/fake_weave"

class SessionsControllerTest < ActionDispatch::IntegrationTest
  include FakeWeave

  test "the layout links only the built stylesheet" do
    get sign_in_path(manual: 1)

    assert_select "link[rel=stylesheet]", count: 1
    assert_select "link[rel=stylesheet][href^=?]", "/assets/tailwind-"
  end

  test "the Weave button submits without Turbo, so the browser follows the redirect to Weave" do
    with_fake_weave do
      get sign_in_path(manual: 1)

      assert_select "form[action=?][data-turbo=false]", auth_weave_path
    end
  end

  test "sign-in starts Weave at once in weave mode" do
    with_weave_mode do
      get sign_in_path

      assert_response :redirect
      location = URI(response.location)
      assert_equal "weave.test", location.host
      query = Rack::Utils.parse_query(location.query)
      assert_equal "S256", query["code_challenge_method"]
      assert query["state"].present?
      assert query["nonce"].present?
    end
  end

  test "the manual page renders in weave mode" do
    with_weave_mode do
      get sign_in_path(manual: 1)

      assert_response :success
      assert_select "form[action=?]", auth_weave_path
    end
  end

  test "dev mode renders the manual page" do
    with_fake_weave do
      get sign_in_path

      assert_response :success
      assert_select "a[href=?]", dev_sign_in_path
    end
  end

  test "missing Weave setup renders the manual page" do
    with_env("STASH_AUTH_MODE" => "weave", "WEAVE_ISSUER" => nil,
      "WEAVE_CLIENT_ID" => nil, "WEAVE_CLIENT_SECRET" => nil) do
      get sign_in_path

      assert_response :success
      assert_includes response.body, "Weave sign-in is not set up"
    end
  end

  test "a signed-in reader who opens sign-in goes to archives" do
    sign_in_as(:viewer)
    get sign_in_path

    assert_redirected_to archives_path
  end

  test "a protected deep link returns after sign-in" do
    with_weave_mode do
      get help_path
      assert_redirected_to sign_in_path

      get sign_in_path
      query = weave_query
      stub_token_endpoint(id_token: id_token_for(nonce: query["nonce"], roles: %w[archivist]))
      get "/auth/callback", params: { code: "abc", state: query["state"] }

      assert_redirected_to help_path
    end
  end

  test "a failed sign-in keeps the return path for a manual retry" do
    with_weave_mode do
      get help_path
      get sign_in_path
      get "/auth/callback", params: { code: "abc", state: "wrong" }
      assert_redirected_to sign_in_path(manual: 1)

      get sign_in_path(manual: 1)
      assert_response :success

      post auth_weave_path
      query = weave_query
      stub_token_endpoint(id_token: id_token_for(nonce: query["nonce"], roles: %w[archivist]))
      get "/auth/callback", params: { code: "abc", state: query["state"] }

      assert_redirected_to help_path
    end
  end

  test "unsafe return paths fall back" do
    controller = SessionsController.new
    unsafe = [
      "https://evil.example/archives", "//evil.example/archives", "/\\evil.example",
      "/%2fevil.example", "/%5cevil.example", "/%252fevil.example", "/archives/../sign_in",
      "/sign_in", "/sign_in?manual=1", "/dev/sign_in", "/auth/callback", "/sign_out",
      "/archives path", "/archives%0a", "", nil
    ]

    unsafe.each do |path|
      assert_nil controller.send(:local_return_path, path), path.inspect
    end
    assert_equal "/archives", controller.send(:local_return_path, "/archives")
    assert_equal "/help", controller.send(:local_return_path, "/help")
  end

  test "the Weave flow signs a person with a role in" do
    with_fake_weave do
      post auth_weave_path
      assert_response :redirect
      location = URI(response.location)
      assert_equal "weave.test", location.host
      query = Rack::Utils.parse_query(location.query)
      assert_equal "S256", query["code_challenge_method"]

      stub_token_endpoint(id_token: id_token_for(nonce: query["nonce"], roles: %w[archivist]))
      get "/auth/callback", params: { code: "abc", state: query["state"] }
      assert_redirected_to archives_path

      get archives_path
      assert_response :success
      assert_includes response.body, "Weave User"
    end
  end

  test "an id_token from a Weave clock that is a few seconds ahead signs a person in" do
    with_fake_weave do
      post auth_weave_path
      query = Rack::Utils.parse_query(URI(response.location).query)

      stub_token_endpoint(id_token: id_token_for(nonce: query["nonce"], iat: 10.seconds.from_now.to_i))
      get "/auth/callback", params: { code: "abc", state: query["state"] }

      assert_redirected_to archives_path
    end
  end

  test "a wrong state fails the sign-in" do
    with_fake_weave do
      post auth_weave_path
      get "/auth/callback", params: { code: "abc", state: "wrong" }

      assert_redirected_to sign_in_path(manual: 1)
      get archives_path
      assert_redirected_to sign_in_path
    end
  end

  test "sign out clears the session" do
    sign_in_as(:viewer)
    delete sign_out_path

    assert_redirected_to sign_in_path(manual: 1)
    get archives_path
    assert_redirected_to sign_in_path
  end

  private

  # Tests boot in dev mode. Weave mode plus FakeWeave gives the production sign-in path.
  def with_weave_mode(&)
    with_fake_weave do
      with_env("STASH_AUTH_MODE" => "weave", &)
    end
  end

  def weave_query
    Rack::Utils.parse_query(URI(response.location).query)
  end
end
