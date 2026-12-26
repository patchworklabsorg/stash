require "test_helper"
require "support/fake_weave"

class Api::V1::ArchivesControllerTest < ActionDispatch::IntegrationTest
  include FakeWeave

  TOKEN = "patch-app-token".freeze
  REPO = "https://github.com/someone/project".freeze

  def post_archive(token: TOKEN, **body)
    post api_v1_archives_path, params: body.to_json,
      headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }
  end

  test "no token is 401" do
    post api_v1_archives_path, params: { url: "https://example.org/" }.to_json, headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
    assert_equal "invalid_token", response.parsed_body["error"]
  end

  test "an inactive token is 401" do
    with_fake_weave do
      stub_introspection(token: TOKEN, active: false)
      post_archive(url: "https://example.org/")
    end

    assert_response :unauthorized
  end

  test "a token without the stash scope is 403" do
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "quilt")
      post_archive(url: "https://example.org/")
    end

    assert_response :forbidden
    assert_equal "insufficient_scope", response.parsed_body["error"]
  end

  test "Weave down is 503" do
    with_fake_weave do
      stub_introspection(token: TOKEN, status: 500)
      post_archive(url: "https://example.org/")
    end

    assert_response :service_unavailable
  end

  test "creates an archive and enqueues the job" do
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      assert_enqueued_with(job: ArchiveJob) do
        post_archive(url: "https://github.com/patchworklabsorg/stash", note: "from krater",
          reference: { patch: "ganymede", submission: "sub_1" })
      end
    end

    assert_response :created
    body = response.parsed_body
    archive = Archive.sole
    assert_equal archive.public_id, body["id"]
    assert_equal "queued", body["status"]
    assert_equal "repo", body["kind"]
    assert_equal({ "patch" => "ganymede", "submission" => "sub_1" }, body["reference"])
    assert_equal FakeWeave::PATCH_APP_CLIENT_ID, archive.client_id
    assert_nil archive.requested_by_sub
    assert_equal [], body["captures"]
  end

  test "a second POST for the same submission and URL returns the first archive with 200" do
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      post_archive(url: "https://example.org/p", reference: { submission: "sub_1" })
      first = response.parsed_body["id"]

      assert_no_difference("Archive.count") do
        post_archive(url: "https://EXAMPLE.org/p/", reference: { submission: "sub_1" })
      end
      assert_response :ok
      assert_equal first, response.parsed_body["id"]

      post_archive(url: "https://example.org/p", reference: { submission: "sub_2" })
      assert_response :created
    end
  end

  # One POST with a token of the client `client_id`. Returns the body.
  def post_as(client_id, **body)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash", client_id: client_id)
      post_archive(**body)
    end
    response.parsed_body
  end

  test "a follow in the same call belongs to the caller, and the second call leaves it as it is" do
    ends_at = 30.days.from_now.change(usec: 0)
    request = { url: REPO, reference: { project: "prj_1", submission: "sub_1" }, follow: { ends_at: ends_at.iso8601, watch: "all" } }

    body = post_as("krater", **request)

    assert_response :created
    assert_equal Archive.sole.public_id, body["id"]
    follow = Follow.sole
    assert_equal "krater", follow.owner
    assert_equal "prj_1", follow.reference_key
    assert_equal ends_at, follow.ends_at
    assert follow.watch_all?
    assert_equal follow.public_id, body["follow"]["id"]
    assert_equal "active", body["follow"]["state"]

    follow.stop!("requested")
    assert_no_enqueued_jobs { body = post_as("krater", **request, follow: {}) }

    assert_response :ok
    assert_equal Archive.sole.public_id, body["id"]
    assert_equal follow.public_id, body["follow"]["id"]
    assert_equal "stopped", body["follow"]["state"]
    assert_equal ends_at, Follow.sole.ends_at
  end

  test "a second call that asks for a follow for the first time starts it" do
    request = { url: REPO, reference: { submission: "sub_1" } }
    body = post_as("krater", **request)
    assert_not body.key?("follow")
    assert_equal 0, Follow.count

    body = post_as("krater", **request, follow: {})

    assert_response :ok
    assert_equal Follow.sole.public_id, body["follow"]["id"]
    assert_in_delta 90.days.from_now, Follow.sole.ends_at, 5
    assert_equal 1, Archive.count
  end

  test "a bad follow or a bad URL is 422 and saves nothing" do
    [ true, { ends_at: "next week" }, { ends_at: 5 }, { watch: "some" }, { ends_at: 1.day.ago.iso8601 }, { ends_at: 2.years.from_now.iso8601 } ].each do |follow|
      body = post_as("krater", url: REPO, follow: follow)

      assert_response :unprocessable_content, follow.inspect
      assert_equal "invalid", body["error"]
    end
    post_as("krater", url: "http://localhost/x", follow: {})
    assert_response :unprocessable_content

    assert_equal 0, Archive.count
    assert_equal 0, Follow.count
  end

  test "an archive that cannot be saved leaves no follow" do
    looks = 0

    # The host resolves to a private address from the last look on: the one of the save.
    stub_method(NetworkGuard, :private_host?, ->(_url) { (looks += 1) > 3 }) { post_as("krater", url: REPO, follow: {}) }

    assert_response :unprocessable_content
    assert_equal 4, looks
    assert_equal 0, Archive.count
    assert_equal 0, Follow.count
  end

  test "a client that cannot own a follow gets 403 for one, and can archive without it" do
    body = post_as(Follow::STASH_OWNER, url: REPO, follow: {})
    assert_response :forbidden
    assert_equal "client_not_allowed", body["error"]
    assert_equal 0, Archive.count

    post_as(Follow::STASH_OWNER, url: REPO)
    assert_response :created
  end

  test "an invalid URL is 422" do
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      post_archive(url: "nope")
    end

    assert_response :unprocessable_content
    assert_equal "invalid", response.parsed_body["error"]
  end

  test "after a rerun, show and index give the newest attempt of each method" do
    archive = create_archive_with_captures({ "git" => "failed", "page" => "done" })
    newest = archive.captures.create!(method_name: "git", status: "done", attempt: 2)
    archive.refresh_status!

    body, list = nil
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archive_path(archive.public_id), headers: { "Authorization" => "Bearer #{TOKEN}" }
      body = response.parsed_body
      get api_v1_archives_path(url: archive.url), headers: { "Authorization" => "Bearer #{TOKEN}" }
      list = response.parsed_body["archives"]
    end

    assert_equal "done", body["status"]
    assert_nil body["problem"]
    assert_equal %w[git page], body["captures"].pluck("method").sort
    assert_includes body["captures"].pluck("id"), newest.public_id
    assert_equal %w[artifacts error error_code finished_at id method started_at status], body["captures"].first.keys.sort
    assert_equal body["captures"], list.sole["captures"]
  end

  test "show returns the archive with captures and artifacts" do
    archive = create_archive_with_captures({ "page" => "done" })
    artifact = archive.captures.first.artifacts.create!(role: "original", filename: "page.mhtml",
      content_type: "multipart/related", byte_size: 3, sha256: "a" * 64)
    artifact.file.attach(io: StringIO.new("abc"), filename: "page.mhtml", content_type: "multipart/related")

    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      with_env("STASH_HOSTS" => "stash.example.org, other.example.org") do
        get api_v1_archive_path(archive.public_id), headers: { "Authorization" => "Bearer #{TOKEN}" }
      end
    end

    assert_response :success
    body = response.parsed_body
    assert_equal archive_url(archive, host: "stash.example.org"), body["page_url"]
    assert_equal "done", body["status"]
    assert_nil body["problem"]
    capture = body["captures"].sole
    assert_equal "page", capture["method"]
    assert_nil capture["error_code"]
    art = capture["artifacts"].sole
    assert_equal artifact.public_id, art["id"]
    assert_equal artifact_url(artifact, host: "stash.example.org"), art["download_url"]
  end

  test "show says that the history of a repository was rewritten" do
    archive = create_archive(url: "https://github.com/someone/project", revision: "b" * 40, previous_revision: "a" * 40, history: "rewritten")

    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archive_path(archive.public_id), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end

    assert_equal "a" * 40, response.parsed_body["previous_revision"]
    assert_equal "rewritten", response.parsed_body["history"]
  end

  test "show says if the original is still there" do
    archive = create_archive(source_state: "gone", source_checked_at: Time.utc(2026, 12, 1))

    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archive_path(archive.public_id), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end

    assert_equal [ "gone", "2026-12-01T00:00:00Z" ], response.parsed_body.values_at("source_state", "source_checked_at")
  end

  test "show carries the problem of a failed archive, so the patch app can say what to fix" do
    archive = create_archive_with_captures({ "document" => "failed", "page" => "done" })
    archive.captures.find_by(method_name: "document").update!(
      error: "NotPublic: Google answered 404 for the Google Slides deck: it is not shared with anyone with the link, or it does not exist. Ask the owner to share it, then run the archive again.",
      error_code: "not_public"
    )

    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archive_path(archive.public_id), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end

    assert_response :success
    body = response.parsed_body
    assert_equal "partial", body["status"]
    assert_equal "not_public", body["problem"]["code"]
    assert_equal "document", body["problem"]["method"]
    assert_includes body["problem"]["message"], "Google Slides deck"
    assert_includes body["problem"]["hint"], "Ask the owner to share it"
    document = body["captures"].find { |c| c["method"] == "document" }
    assert_equal "not_public", document["error_code"]
  end

  test "show for an unknown id or a raw UUID is 404" do
    archive = create_archive
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archive_path("arc_nope"), headers: { "Authorization" => "Bearer #{TOKEN}" }
      assert_response :not_found

      get api_v1_archive_path(archive.id), headers: { "Authorization" => "Bearer #{TOKEN}" }
      assert_response :not_found
    end
  end

  test "index lists the archives of a URL" do
    a = create_archive(url: "https://example.org/p?utm_source=x")
    create_archive(url: "https://example.org/other")

    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archives_path(url: "https://example.org/p"), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end

    assert_response :success
    assert_equal [ a.public_id ], response.parsed_body["archives"].map { |x| x["id"] }
  end

  def get_archives(**params)
    with_fake_weave do
      stub_introspection(token: TOKEN, scope: "stash")
      get api_v1_archives_path(params), headers: { "Authorization" => "Bearer #{TOKEN}" }
    end
    response.parsed_body
  end

  test "index takes filters without a URL, together" do
    match = create_archive(url: "https://github.com/a/b", client_id: "krater", reference: { "project" => "prj_1", "patch" => "ganymede" })
    create_archive(url: "https://github.com/a/c", client_id: "krater", reference: { "project" => "prj_2", "patch" => "ganymede" })
    create_archive(url: "https://github.com/a/d", client_id: "other", reference: { "project" => "prj_1", "patch" => "ganymede" })

    body = get_archives(app: "krater", kind: "repo", status: "queued", reference: { project: "prj_1", patch: "ganymede" })

    assert_response :success
    assert_equal [ match.public_id ], body["archives"].pluck("id")
    assert_equal 1, body["total"]
  end

  test "index filters the archives of a URL" do
    old = create_archive(url: "https://example.org/p", created_at: Time.utc(2026, 1, 5))
    create_archive(url: "https://example.org/p")
    create_archive(url: "https://example.org/other", created_at: Time.utc(2026, 1, 5))

    body = get_archives(url: "https://example.org/p/", to: "2026-01-05")

    assert_equal [ old.public_id ], body["archives"].pluck("id")
  end

  test "index has pages of 50 and a total" do
    archives = Array.new(51) { |i| create_archive(url: "https://github.com/a/r#{i}", created_at: i.minutes.ago) }

    body = get_archives(kind: "repo", page: 2)

    assert_equal 51, body["total"]
    assert_equal [ archives.last.public_id ], body["archives"].pluck("id")

    assert_empty get_archives(kind: "repo", page: "9" * 30)["archives"]
    assert_response :success
  end

  test "index without a URL or a filter, or with a blank URL, is 422" do
    [ {}, { url: "" }, { url: "", status: "failed" }, { status: "" }, { page: 2 } ].each do |params|
      body = get_archives(**params)

      assert_response :unprocessable_content, params.inspect
      assert_equal "url_required", body["error"]
    end
  end

  test "index with a bad filter value is 422 and names the parameter" do
    body = get_archives(status: "nope", from: "yesterday")

    assert_response :unprocessable_content
    assert_equal "invalid", body["error"]
    assert_equal [ "status has a value that is not valid", "from has a value that is not valid" ], body["details"]
  end
end
