require "test_helper"
require "support/repository_zip"

# The pages that show the files of an archived repository. Everything in them is hostile.
class RepositoryFilesControllerTest < ActionDispatch::IntegrationTest
  include RepositoryZip

  HTML_NAME = "<img src=x onerror=alert(1)>.txt".freeze
  SVG = '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'.freeze

  setup do
    @capture = create_repository_capture({
      "README.md" => "# Hello\n\n<script>alert(1)</script>\n\n[site](https://example.org/)\n",
      "app/models/user.rb" => "class User\n  # <b>bold</b>\nend\n",
      "app/logo.svg" => SVG,
      "app/photo.png" => "\x89PNG\0png".b,
      "app/data.bin" => "\0\1\2".b,
      "dir/page.html" => "<script>alert(1)</script>",
      "big.txt" => "x" * (1.megabyte + 1),
      HTML_NAME => "hostile name"
    })
  end

  test "signed out goes to sign-in on every route" do
    routes.each do |path|
      get path
      assert_redirected_to sign_in_path, path
    end
  end

  test "the page of an archive has one primary button, for the files" do
    sign_in_as(:admin)

    get archive_path(@capture.archive)

    assert_select ".btn-primary", count: 1
    assert_select ".page-actions a.btn-primary[href=?]", capture_files_path(@capture)
  end

  test "the page title escapes a hostile file name once" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{RepositoryZip::ROOT}/#{HTML_NAME}")

    assert_response :success
    assert_includes response.body, "<title>#{ERB::Util.html_escape(HTML_NAME)} · codeberg.org · Stash</title>"
  end

  # Every Stash role can read archives, and nobody signs in without a role. So the policy itself
  # says no here, to prove that every route asks it.
  test "a person whom ArchivePolicy refuses gets 403 on every route" do
    sign_in_as(:viewer)

    stub_method(ArchivePolicy, :new, ->(user, record) { ApplicationPolicy.new(user, record) }) do
      routes.each do |path|
        get path
        assert_response :forbidden, path
      end
    end
  end

  test "the root lists the directories and the files" do
    sign_in_as(:viewer)

    get capture_files_path(@capture)

    assert_response :success
    assert_select "a[href=?]", capture_files_path(@capture, path: "app"), text: "app"
    assert_select "td", text: "4 files"
    assert_select "a[href=?]", capture_file_path(@capture, name: "#{ROOT}/README.md"), text: "README.md"
    assert_select "a", text: "user.rb", count: 0
  end

  test "a directory lists its own files" do
    sign_in_as(:viewer)

    get capture_files_path(@capture, path: "app/models")

    assert_select "a[href=?]", capture_file_path(@capture, name: "#{ROOT}/app/models/user.rb"), text: "user.rb"
    assert_select "a", text: "README.md", count: 0
  end

  test "a file name with HTML in it is text" do
    sign_in_as(:viewer)

    get capture_files_path(@capture)
    assert_select "a", text: HTML_NAME
    assert_select "img[src=x]", count: 0

    get capture_file_path(@capture, name: "#{ROOT}/#{HTML_NAME}")
    assert_response :success
    assert_select "h1", text: HTML_NAME
    assert_select "img[src=x]", count: 0
  end

  test "a text file has line numbers and colors, and its HTML is text" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{ROOT}/app/models/user.rb")

    assert_response :success
    assert_select ".source-lines", text: "1\n2\n3"
    assert_select ".source-text .k", text: "class"
    assert_select ".source-text b", count: 0
    assert_equal "class User\n  # <b>bold</b>\nend\n", css_select(".source-text").text
  end

  test "an HTML file is shown as source and downloaded as bytes, never as a page" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{ROOT}/dir/page.html")
    assert_equal "<script>alert(1)</script>", css_select(".source-text").text

    get capture_raw_file_path(@capture, name: "#{ROOT}/dir/page.html")
    assert_equal "application/octet-stream", response.media_type
    assert_match(/\Aattachment/, response.headers["Content-Disposition"])
    assert_sandboxed
  end

  test "an image is shown, and an SVG only through the sandbox" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{ROOT}/app/logo.svg")
    assert_select "img[src=?]", capture_raw_file_path(@capture, name: "#{ROOT}/app/logo.svg")
    assert_not_includes response.body, "alert(1)"

    get capture_raw_file_path(@capture, name: "#{ROOT}/app/logo.svg")
    assert_equal "image/svg+xml", response.media_type
    assert_equal SVG, response.body
    assert_sandboxed

    get capture_raw_file_path(@capture, name: "#{ROOT}/app/logo.svg", download: 1)
    assert_match(/\Aattachment/, response.headers["Content-Disposition"])
    assert_equal "application/octet-stream", response.media_type
  end

  test "a binary file has a download link and no text" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{ROOT}/app/data.bin")

    assert_select ".source", count: 0
    assert_select "a[href=?]", capture_raw_file_path(@capture, name: "#{ROOT}/app/data.bin", download: 1)
    assert_includes response.body, "This is a binary file"
  end

  test "a file past the limit is not shown" do
    sign_in_as(:viewer)

    get capture_file_path(@capture, name: "#{ROOT}/big.txt")

    assert_response :success
    assert_select ".source", count: 0
    assert_includes response.body, "too large to show"
  end

  test "a file past the raw limit comes from the zip only" do
    capture = create_repository_capture({ "huge.png" => "\0" * (20.megabytes + 1) })
    sign_in_as(:viewer)

    get capture_file_path(capture, name: "#{ROOT}/huge.png")
    assert_select "img[src*=raw]", count: 0
    assert_select "a", text: /Download the zip/

    get capture_raw_file_path(capture, name: "#{ROOT}/huge.png")
    assert_response :content_too_large
  end

  test "a path that leaves the root is 404" do
    sign_in_as(:viewer)

    [ "../../etc/passwd", "#{ROOT}/../../etc/passwd", "/etc/passwd", "#{ROOT}/app/../README.md", "", "#{ROOT}/", "#{ROOT}/app/" ].each do |name|
      get capture_file_path(@capture, name: name)
      assert_response :not_found, name

      get capture_raw_file_path(@capture, name: name)
      assert_response :not_found, name
    end
    get capture_files_path(@capture, path: "../..")
    assert_response :not_found
  end

  test "the README frame has the rendered document and a policy that runs nothing" do
    sign_in_as(:viewer)

    get capture_readme_path(@capture)

    assert_response :success
    assert_select "h1", text: "Hello"
    assert_select "script", count: 0
    assert_not_includes response.body, "alert(1)"
    assert_select "a[target=_blank][rel='noopener noreferrer nofollow']", text: "site"
    assert_sandboxed
  end

  test "a README that nests too deep or is too long to render is shown as text" do
    sign_in_as(:viewer)

    [ ">" * 100_000, "a *b* " * 60_000 ].each do |readme|
      get capture_readme_path(create_repository_capture({ "README.md" => readme }))

      assert_response :success
      assert_equal readme.strip, css_select("pre.plain").text.strip
    end
  end

  test "a README that is a symbolic link shows the file it points to" do
    sign_in_as(:viewer)

    { "docs/guide.md" => "Guide", "./docs/../docs/guide.md" => "Guide", "missing.md" => "missing.md",
      "../../docs/guide.md" => "../../docs/guide.md", "/docs/guide.md" => "/docs/guide.md", "README.md" => "README.md", "a\0b" => "binary file" }.each do |target, text|
      files = { "README.md" => target, "docs/guide.md" => "# Guide" }
      get capture_readme_path(create_repository_capture(files, zip: zip_with_link(files, "README.md")))

      assert_response :success, target
      assert_includes css_select("body").text, text
    end
  end

  test "a README link that is too long for a path is not followed" do
    target = "./" * 2045 + "docs/guide.md"
    files = { "README.md" => target, "docs/guide.md" => "# Guide" }
    sign_in_as(:viewer)

    get capture_readme_path(create_repository_capture(files, zip: zip_with_link(files, "README.md")))

    assert_response :success
    assert_select "h1", count: 0
    assert_includes css_select("body").text, "docs/guide.md"
  end

  test "a symbolic link with the name of an image is shown as the path it holds" do
    files = { "logo.png" => "assets/logo.png" }
    capture = create_repository_capture(files, zip: zip_with_link(files, "logo.png"))
    sign_in_as(:viewer)

    get capture_file_path(capture, name: "#{ROOT}/logo.png")
    assert_select "img[src*=raw]", count: 0
    assert_equal "assets/logo.png", css_select(".source-text").text
    assert_includes response.body, "A symbolic link"

    get capture_raw_file_path(capture, name: "#{ROOT}/logo.png")
    assert_equal "application/octet-stream", response.media_type
  end

  test "a file that is not in storage says so on every page" do
    %w[files.txt zip].each do |lost|
      capture = create_repository_capture({ "README.md" => "# Hello" })
      blob = capture.artifacts.find { |artifact| artifact.filename.end_with?(lost) }.file.blob
      blob.service.delete(blob.key)
      sign_in_as(:viewer)

      get lost == "zip" ? capture_file_path(capture, name: "#{ROOT}/README.md") : capture_files_path(capture)
      assert_response :unprocessable_content
      get capture_readme_path(capture)
      assert_response :unprocessable_content
    end
  end

  test "the archive page has the README in a sandboxed frame, and a link to the files" do
    sign_in_as(:viewer)

    get archive_path(@capture.archive)

    assert_response :success
    assert_select "iframe[src=?][sandbox=?]", capture_readme_path(@capture), "allow-popups allow-popups-to-escape-sandbox"
    assert_select "a[href=?]", capture_files_path(@capture)
    assert_equal "frame-src 'self'", response.headers["Content-Security-Policy"]
  end

  test "the files of an earlier run stay readable, and the page shows the newest run" do
    archive = @capture.archive
    newer = archive.captures.create!(method_name: "git", status: "failed", position: 0, attempt: 2)
    archive.update_column(:revision, "f" * 40)
    sign_in_as(:viewer)

    get archive_path(archive)
    assert_select "iframe", count: 0
    assert_select "#run-1 a[href=?]", capture_files_path(@capture)

    get capture_files_path(@capture)
    assert_response :success
    assert_select "code", text: "0123456789ab"

    get capture_files_path(newer)
    assert_response :not_found
  end

  test "the archive page opens when the list of files is not in storage" do
    @capture.artifacts.find_by!(filename: "files.txt").file.blob.then { |blob| blob.service.delete(blob.key) }
    sign_in_as(:viewer)

    get archive_path(@capture.archive)

    assert_response :success
    assert_select "iframe", count: 0
  end

  test "a repository without a README has no frame" do
    capture = create_repository_capture({ "docs/README.md" => "not at the root" })
    sign_in_as(:viewer)

    get archive_path(capture.archive)
    assert_select "iframe", count: 0

    get capture_readme_path(capture)
    assert_response :not_found
  end

  test "a capture without a zip of its files is 404" do
    capture = create_archive_with_captures({ "page" => "done" }).captures.first
    sign_in_as(:viewer)

    get capture_files_path(capture)
    assert_response :not_found

    get capture_files_path("nope")
    assert_response :not_found
  end

  test "a damaged zip says so" do
    capture = create_repository_capture({ "a.txt" => "text" }, zip: "not a zip")
    sign_in_as(:viewer)

    get capture_file_path(capture, name: "#{ROOT}/a.txt")

    assert_response :unprocessable_content
    assert_includes response.body, "cannot read the files"
  end

  private

  def zip_with_link(files, path)
    zip = Zip::File.open_buffer(StringIO.new(zip_of(files)))
    zip.find_entry("#{ROOT}/#{path}").instance_variable_set(:@ftype, :symlink)
    zip.comment = "a change, so that the directory is written again"
    zip.write_buffer.string
  end

  def routes
    name = "#{ROOT}/README.md"
    [ capture_files_path(@capture), capture_file_path(@capture, name: name), capture_raw_file_path(@capture, name: name), capture_readme_path(@capture) ]
  end

  def assert_sandboxed
    assert_equal SandboxedContent::FRAME_CSP, response.headers["Content-Security-Policy"]
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal "SAMEORIGIN", response.headers["X-Frame-Options"]
  end
end
