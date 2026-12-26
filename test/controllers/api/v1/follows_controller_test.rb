require "test_helper"
require "support/fake_weave"

class Api::V1::FollowsControllerTest < ActionDispatch::IntegrationTest
  include FakeWeave

  TOKEN = "patch-app-token".freeze
  OTHER = "other-app-token".freeze
  URL = "https://github.com/someone/project".freeze

  def api(method, path, body: nil, params: nil, token: TOKEN)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
      stub_introspection(token: OTHER, scope: "stash", client_id: "quilt")
      send(method, path, params: body ? body.to_json : params,
        headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" })
    end
    response.parsed_body
  end

  test "no token is 401" do
    post api_v1_follows_path, params: { url: URL }.to_json

    assert_response :unauthorized
  end

  test "a follow starts, and the same call again renews it" do
    body = with_env("STASH_HOSTS" => "stash.example.org") do
      api(:post, api_v1_follows_path, body: { url: URL, reference: { project: "prj_1" }, ends_at: 30.days.from_now.iso8601 })
    end

    assert_response :created
    assert_match(/\Afol_/, body["id"])
    assert_equal "active", body["state"]
    assert_equal({ "project" => "prj_1" }, body["reference"])
    assert_equal 0, body["archives_count"]
    assert_equal timeline_archives_url(url: URL, host: "stash.example.org"), body["timeline_url"]

    again = api(:post, api_v1_follows_path, body: { url: URL, reference: { project: "prj_1" } })
    assert_response :ok
    assert_equal body["id"], again["id"]
    assert_in_delta 90.days.from_now, Time.iso8601(again["ends_at"]), 5
  end

  test "a bad URL or end time is 422" do
    api(:post, api_v1_follows_path, body: { url: "http://localhost/x" })
    assert_response :unprocessable_content

    body = api(:post, api_v1_follows_path, body: { url: URL, ends_at: "next week" })
    assert_response :unprocessable_content
    assert_equal "invalid", body["error"]

    api(:post, api_v1_follows_path, body: { url: URL, ends_at: 2.years.from_now.iso8601 })
    assert_response :unprocessable_content
  end

  test "watch is default or all, and a renewal without it keeps it" do
    assert_equal "default", api(:post, api_v1_follows_path, body: { url: URL })["watch"]
    assert_equal "all", api(:post, api_v1_follows_path, body: { url: URL, watch: "all" })["watch"]
    assert_equal "all", api(:post, api_v1_follows_path, body: { url: URL })["watch"]

    [ "tags", "", [ "all" ], false ].each do |watch|
      body = api(:post, api_v1_follows_path, body: { url: URL, watch: watch })
      assert_response :unprocessable_content
      assert_equal [ "Watch is not included in the list" ], body["details"]
    end
    assert_equal "all", Follow.sole.watch
  end

  test "one follow, and the follows of a URL" do
    follow, = Follow.start!(url: URL, owner: "krater")

    assert_equal follow.public_id, api(:get, api_v1_follow_path(follow))["id"]
    assert_equal [ follow.public_id ], api(:get, api_v1_follows_path, params: { url: "#{URL}/" })["follows"].pluck("id")

    api(:get, api_v1_follows_path)
    assert_response :unprocessable_content
  end

  test "the owner stops a follow; another app cannot" do
    follow, = Follow.start!(url: URL, owner: "krater")

    body = api(:delete, api_v1_follow_path(follow), token: OTHER)
    assert_response :forbidden
    assert_equal "not_owner", body["error"]
    assert follow.reload.active?

    body = api(:delete, api_v1_follow_path(follow))
    assert_response :ok
    assert_equal "stopped", body["state"]
    assert_equal "requested", body["stop_reason"]
    assert_nil body["next_check_at"]
  end

  test "a token without a client_id cannot follow" do
    with_fake_weave do
      stub_introspection(token: "no-client", scope: "stash", client_id: nil)
      post api_v1_follows_path, params: { url: URL }.to_json,
        headers: { "Authorization" => "Bearer no-client", "Content-Type" => "application/json" }
    end

    assert_response :forbidden
    assert_equal "client_not_allowed", response.parsed_body["error"]

    follow, = Follow.start!(url: URL, owner: "krater")
    with_fake_weave do
      stub_introspection(token: "no-client", scope: "stash", client_id: nil)
      delete api_v1_follow_path(follow), headers: { "Authorization" => "Bearer no-client" }
    end
    assert_equal "client_not_allowed", response.parsed_body["error"]
  end

  test "an unknown follow is 404" do
    api(:get, api_v1_follow_path("fol_nope"))

    assert_response :not_found
  end
end
