require "test_helper"
require "support/fake_weave"

class Api::V1::ResultsControllerTest < ActionDispatch::IntegrationTest
  include FakeWeave

  TOKEN = "patch-app-token".freeze
  OTHER = "other-app-token".freeze
  NO_CLIENT = "no-client-token".freeze
  FILES = [ { name: "jobs/1/outputs/model.pt", size_bytes: 7, sha256: "a" * 64 }, { name: "manifest.json", size_bytes: 5, sha256: "b" * 64 } ].freeze
  BODY = { url: "https://krater.example.org/admin/archives/1", reference: { patch: "ganymede", project_title: "Rover" }, files: FILES }.freeze

  def api(method, project, body: nil, token: TOKEN)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
      stub_introspection(token: OTHER, scope: "stash", client_id: "quilt")
      stub_introspection(token: NO_CLIENT, scope: "stash", client_id: nil)
      send(method, "/api/v1/results/#{project}", params: body&.to_json,
        headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" })
    end
    response.parsed_body
  end

  test "no token is 401" do
    put "/api/v1/results/prj_1", params: BODY.to_json
    assert_response :unauthorized
    delete "/api/v1/results/prj_1"
    assert_response :unauthorized
  end

  test "malformed JSON is a JSON 422, as for an archive" do
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
      put "/api/v1/results/prj_1", params: "{bad", headers: { "Authorization" => "Bearer #{TOKEN}", "Content-Type" => "application/json" }
    end
    assert_response :unprocessable_content
    assert_equal "invalid", response.parsed_body["error"]
    assert_equal 0, ResultRecord.count
  end

  test "a PUT makes the record, and the same PUT again makes no second one" do
    body = with_env("STASH_HOSTS" => "stash.example.org") { api(:put, "prj_1", body: BODY) }

    assert_response :created
    record = ResultRecord.sole
    assert_equal [ record.public_id, "prj_1", 2, 12 ], body.values_at("id", "project", "files_count", "total_bytes")
    assert_equal({ "patch" => "ganymede", "project_title" => "Rover", "project" => "prj_1" }, body["reference"])
    assert_equal result_url(record, host: "stash.example.org"), body["page_url"]
    assert_equal "krater", record.client_id
    assert_equal FILES.map(&:stringify_keys), record.files

    again = api(:put, "prj_1", body: BODY)
    assert_response :ok
    assert_equal body["id"], again["id"]
    assert_equal 1, ResultRecord.count
  end

  test "a later PUT replaces the values" do
    api(:put, "prj_1", body: BODY)
    body = api(:put, "prj_1", body: BODY.merge(url: "https://krater.example.org/admin/archives/2", files: FILES.first(1), reference: {}))

    assert_response :ok
    assert_equal [ "https://krater.example.org/admin/archives/2", 1, 7, { "project" => "prj_1" } ],
      body.values_at("url", "files_count", "total_bytes", "reference")
  end

  test "a DELETE removes the caller's record only" do
    api(:put, "prj_1", body: BODY)
    api(:put, "prj_1", body: BODY, token: OTHER)
    assert_response :created

    api(:delete, "prj_1")
    assert_response :no_content
    assert_equal [ "quilt" ], ResultRecord.pluck(:client_id)

    assert_equal "not_found", api(:delete, "prj_1")["error"]
    assert_response :not_found
  end

  test "a token without a client_id owns no record" do
    assert_equal "client_not_allowed", api(:put, "prj_1", body: BODY, token: NO_CLIENT)["error"]
    assert_response :forbidden
    api(:delete, "prj_1", token: NO_CLIENT)
    assert_response :forbidden
    assert_equal 0, ResultRecord.count
  end

  test "a bad value is 422, and the record stays as it was" do
    api(:put, "prj_1", body: BODY)

    [ BODY.except(:files), BODY.except(:url), BODY.merge(reference: { a: { b: 1 } }), {}, [] ].each do |body|
      assert_equal "invalid", api(:put, "prj_1", body: body)["error"], body.inspect
      assert_response :unprocessable_content
    end
    assert_equal 2, ResultRecord.sole.files_count
  end

  test "a body over the limit is 413" do
    stub_const(Api::V1::ResultsController, :MAX_BODY_BYTES, 100) { api(:put, "prj_1", body: BODY) }

    assert_response :content_too_large
    assert_equal 0, ResultRecord.count
  end

  test "a project id can have dots and escaped characters" do
    api(:put, "v1.2%20a%00", body: BODY)

    assert_response :created
    assert_equal "v1.2 a", ResultRecord.sole.project
  end

  test "no API call reads a record" do
    api(:put, "prj_1", body: BODY)
    record = ResultRecord.sole

    [ "/api/v1/results/prj_1", "/api/v1/results", api_v1_archive_path(record), api_v1_archive_path("arc_#{record.encoded_id}") ].each do |path|
      with_fake_weave do
        stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
        get path, headers: { "Authorization" => "Bearer #{TOKEN}" }
      end
      assert_response :not_found, path
    end
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
      get api_v1_archives_path(app: "krater"), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end
    assert_equal 0, response.parsed_body["total"]
  end
end
