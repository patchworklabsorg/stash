# The files of an archived repository, for the pages: the names from files.txt and the bytes from
# source.zip, both made by Capturers::Git and both in storage.
#
# A file is known by its name as files.txt lists it, with the root directory of the zip:
# "stash-0123456789ab/app/models/archive.rb". The pages show the path without the root. The names
# are hostile: they can hold HTML, "..", and anything else git accepts. They are only compared,
# shown (escaped) and sent back in a query parameter, never used as a path on this host.
class RepositoryFiles
  LIST_FILENAME = "files.txt".freeze
  # The list is read to this size. 200,000 files with names of 150 bytes fit.
  MAX_LIST_BYTES = 32.megabytes
  # One page of a directory shows this many directories and this many files.
  MAX_ROWS = 1000

  # The longest path a symbolic link can hold on Linux. Pathname needs minutes for a megabyte.
  MAX_LINK_BYTES = 4096

  # The README names that the archive page shows, best first.
  README = /\Areadme(\.(?:md|markdown|mdown|mkd|txt|rst|adoc|org))?\z/i
  MARKDOWN = /\.(?:md|markdown|mdown|mkd)\z/i

  # `name` is the name in files.txt, `path` the path in the repository, `size` in bytes.
  Item = Data.define(:name, :path, :size) do
    def basename = path.split("/").last.to_s
    def markdown? = path.match?(MARKDOWN)
  end
  Folder = Data.define(:path, :files) do
    def basename = path.split("/").last.to_s
  end
  # `hidden` counts the rows that are left out. `cut` is true when the list was too long to read.
  Listing = Data.define(:path, :folders, :files, :hidden, :cut)

  # The path in the repository of a name in files.txt: without the root directory, and without the
  # quotes around a name that is escaped.
  def self.path_of(name)
    name = name[1..].delete_suffix('"') if name.start_with?('"')
    name.partition("/").last
  end

  attr_reader :capture

  def initialize(capture)
    @capture = capture
  end

  # False when the capture has no files to read: it is not a finished git capture, the repository is
  # empty or past a limit, or the capture is older than the zip.
  def available?
    capture.method_name == "git" && capture.status == "done" && zip_artifact.present? && list_artifact.present?
  end

  def zip_artifact
    @zip_artifact ||= capture.artifacts.find { |artifact| artifact.role == "rendition" && artifact.content_type == "application/zip" }
  end

  # The start of the commit that this capture holds. The capturer puts it in the name of the zip.
  # Archive#revision is the commit of the newest run, so it can differ from an earlier capture's.
  def commit
    zip_artifact.filename[/-(\h{12})\.zip\z/, 1]
  end

  # What is in one directory. `path` is "" for the root. Nil when there is no such directory.
  def listing(path)
    prefix = path.empty? ? "" : "#{path}/"
    folders = Hash.new(0)
    files = []
    hidden = 0
    cut = each_item do |item|
      next unless item.path.start_with?(prefix)

      head, slash, = item.path.delete_prefix(prefix).partition("/")
      if slash.empty?
        files.size < MAX_ROWS ? files << item : hidden += 1
      elsif folders.key?(head) || folders.size < MAX_ROWS
        folders[head] += 1
      else
        hidden += 1
      end
    end == :cut
    return nil if path.present? && folders.empty? && files.empty?

    Listing.new(path:, hidden:, cut:, files: files.sort_by { |item| item.basename.downcase },
                folders: folders.map { |head, count| Folder.new(path: "#{prefix}#{head}", files: count) }.sort_by { |folder| folder.basename.downcase })
  end

  # The README at the root of the repository, or nil. An artifact never changes, so the answer is
  # cached: the archive page asks for it on each load.
  def readme
    name, size = Rails.cache.fetch([ "repository-readme", list_artifact.id ]) do
      found = find_readme
      found && [ found.name, found.size ]
    end
    name && Item.new(name:, path: self.class.path_of(name), size:)
  end

  # The README and its bytes. When it is a symbolic link, the zip holds the path it points to, so
  # this follows it, once, to a file in the repository. Nil without a README.
  def readme_document(limit:)
    item = readme or return
    entry = entry(item.name) or return
    content = read(entry, limit:)
    return [ item, content ] if !entry.symlink? || content.bytesize > MAX_LINK_BYTES || content.include?("\0")

    root = item.name.partition("/").first
    target = Pathname.new(content).cleanpath.to_s
    return [ item, content ] if target.start_with?("/", "../")

    linked = entry("#{root}/#{StoredZip.printable_name(target)}")
    return [ item, content ] unless linked && !linked.symlink?

    [ Item.new(name: linked.name, path: self.class.path_of(linked.name), size: linked.size), read(linked, limit:) ]
  end

  # The entry of one file (StoredZip::Entry), or nil.
  def entry(name)
    zip.find(name) unless name.empty? || name.end_with?("/")
  end

  def read(entry, limit:)
    zip.read(entry, limit:)
  end

  private

  def zip
    @zip ||= StoredZip.new(zip_artifact.file.blob)
  end

  def list_artifact
    @list_artifact ||= capture.artifacts.find { |artifact| artifact.role == "metadata" && artifact.filename == LIST_FILENAME }
  end

  def find_readme
    found = []
    each_item { |item| found << item if item.path.match?(README) }
    found.min_by { |item| [ item.markdown? ? 0 : 1, item.path.include?(".") ? 0 : 1, item.path ] }
  end

  # Yields an Item for each file in files.txt. After the header (the commit and the notes) and an
  # empty line, each line has a size and a name. Returns :cut when the list is past MAX_LIST_BYTES.
  def each_item
    header = true
    each_line do |line|
      if header
        header = !line.empty?
        next
      end
      size, name = line.match(/\A *(\d+)  (.+)\z/n)&.captures
      next unless name

      name = StoredZip.printable_name(name)
      yield Item.new(name:, path: self.class.path_of(name), size: size.to_i)
    end
  end

  def each_line(&block)
    total = 0
    rest = "".b
    list_artifact.file.blob.download do |chunk|
      total += chunk.bytesize
      return :cut if total > MAX_LIST_BYTES

      rest << chunk
      complete, newline, partial = rest.rpartition("\n")
      next if newline.empty?

      complete.each_line(chomp: true, &block)
      rest = +partial
    end
    yield rest unless rest.empty?
    nil
  end
end
