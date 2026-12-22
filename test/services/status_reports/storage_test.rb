require "test_helper"

class StatusReports::StorageTest < ActiveSupport::TestCase
  def store_file(archive, bytes, **attributes)
    capture = archive.captures.create!(method_name: "page", status: "done", attempt: archive.captures.count + 1)
    capture.artifacts.create!(role: "original", filename: "a", content_type: "text/plain", byte_size: bytes, sha256: "0" * 64, **attributes)
  end

  test "counts in total, for 30 days, for each kind and app and for the largest follows" do
    follow, = Follow.start!(url: "https://github.com/a/b", owner: "krater")
    repo = create_archive(url: "https://github.com/a/b", client_id: "krater", follow: follow)
    page = create_archive(url: "https://example.org/a", created_at: 40.days.ago)
    create_archive(url: "https://example.org/empty")
    # Two attempts: both hold storage.
    store_file(repo, 100)
    store_file(repo, 50)
    store_file(page, 7, created_at: 40.days.ago)

    data = StatusReports::Storage.call

    assert_equal({ bytes: 157, files: 3, archives: 3 }, data[:total])
    assert_equal({ bytes: 150, files: 2, archives: 2 }, data[:added])
    assert_equal [ [ "repo", 150, 2, 1 ], [ "page", 7, 1, 2 ] ], data[:kinds].map(&:values)
    assert_equal [ [ "krater", 150, 2, 1 ], [ nil, 7, 1, 2 ] ], data[:apps].map(&:values)
    assert_equal [ [ follow.public_id, 150, 1 ] ], data[:follows].map { |row| row.values_at(:id, :bytes, :archives) }
  end

  test "an empty Stash has zeros" do
    assert_equal({ bytes: 0, files: 0, archives: 0 }, StatusReports::Storage.call[:total])
  end
end
