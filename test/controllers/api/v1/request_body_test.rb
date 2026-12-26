require "test_helper"
require "support/fake_weave"

# The two calls with a JSON body read it in the same way.
class Api::V1::RequestBodyTest < ActionDispatch::IntegrationTest
  include FakeWeave

  TOKEN = "patch-app-token".freeze

  def paths = [ api_v1_archives_path, api_v1_follows_path ]

  def post_raw(path, body)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: "krater")
      post path, params: body, headers: { "Authorization" => "Bearer #{TOKEN}", "Content-Type" => "text/plain" }
    end
    response.parsed_body
  end

  test "a body over 16 kB is refused and stores nothing" do
    body = { url: "https://example.org/project", note: "x" * 16.kilobytes }.to_json

    paths.each do |path|
      assert_equal({ "error" => "payload_too_large" }, post_raw(path, body), path)
      assert_response :content_too_large
    end
    assert_equal [ 0, 0 ], [ Archive.count, Follow.count ]
  end

  test "a body that is not JSON, or not an object, counts as an empty one" do
    paths.product([ "{not json", "[1]", "\"text\"", "" ]).each do |path, body|
      assert_equal "invalid", post_raw(path, body)["error"], "#{path} #{body}"
      assert_response :unprocessable_content
    end
    assert_equal [ 0, 0 ], [ Archive.count, Follow.count ]
  end
end
