# A git capture with source.zip and files.txt, as Capturers::Git stores them, from a hash of paths
# and contents. No git runs.
module RepositoryZip
  ROOT = "app-0123456789ab".freeze

  def create_repository_capture(files, zip: nil)
    archive = create_archive_with_captures({ "git" => "done" }, url: "https://codeberg.org/owner/app")
    capture = archive.captures.first
    zip ||= zip_of(files)
    list = +"commit #{"a" * 40}\nsubmodule lib/x #{"b" * 40} https://example.org/x: included\n\n"
    files.each { |path, content| list << format("%10d  %s\n", content.bytesize, Capturers::Git.one_line("#{ROOT}/#{path}".b)) }
    store_artifact(capture, "original", "app.bundle", "application/x-git-bundle", "bundle")
    store_artifact(capture, "rendition", "#{ROOT}.zip", "application/zip", zip)
    store_artifact(capture, "metadata", "files.txt", "text/plain", list)
    capture
  end

  def zip_of(files)
    Zip::OutputStream.write_buffer do |out|
      files.each do |path, content|
        out.put_next_entry("#{ROOT}/#{path}")
        out.write(content)
      end
    end.string
  end

  def store_artifact(capture, role, filename, content_type, content)
    artifact = capture.artifacts.build(role: role, filename: filename, content_type: content_type,
      byte_size: content.bytesize, sha256: Digest::SHA256.hexdigest(content))
    artifact.file.attach(io: StringIO.new(content), filename: filename, content_type: content_type, identify: false)
    artifact.save!
    artifact
  end
end
