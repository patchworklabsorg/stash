# The files of an archived repository: a directory, one file, the bytes of one file, and the README
# for the frame on the archive page. The content is hostile. A page shows names and text escaped;
# bytes and the rendered README leave with the policy of SandboxedContent.
class RepositoryFilesController < ApplicationController
  include SandboxedContent

  # A text file past this has no page, only a download.
  MAX_TEXT_BYTES = 1.megabyte
  # An image or a download past this comes from the zip of the whole repository only.
  MAX_RAW_BYTES = 20.megabytes
  # Shown as an image. An SVG too: an <img> runs no script and loads nothing, and the policy of the
  # response holds when someone opens the address itself.
  IMAGE_TYPES = {
    ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
    ".webp" => "image/webp", ".avif" => "image/avif", ".bmp" => "image/bmp", ".ico" => "image/x-icon",
    ".svg" => "image/svg+xml"
  }.freeze
  # Git's own rule: a NUL in the first bytes means a binary file.
  BINARY_PEEK_BYTES = 8000

  before_action :set_files

  rescue_from StoredZip::TooLarge, with: :render_too_large
  rescue_from StoredZip::Unreadable, with: :render_unreadable

  # One directory: ?path=app/models, or the root without it.
  def index
    @listing = @files.listing(params[:path].to_s) or raise ActiveRecord::RecordNotFound
  end

  # One file: ?name=<the name in files.txt>.
  def show
    set_entry
    @image = IMAGE_TYPES.key?(extension)
    return if @image || @entry.size > MAX_TEXT_BYTES

    content = @files.read(@entry, limit: MAX_TEXT_BYTES)
    @text = text_from(content)
    @source = SourceHighlighter.call(@text, filename: @path.split("/").last) if @text
  end

  # The bytes of one file: an image inline, everything else as a download.
  def raw
    set_entry
    content = @files.read(@entry, limit: MAX_RAW_BYTES)
    type = IMAGE_TYPES[extension] unless params[:download]
    sandbox_response
    send_data content, type: type || "application/octet-stream", disposition: type ? "inline" : "attachment",
      filename: @path.split("/").last
  end

  # The document inside the frame on the archive page.
  def readme
    item = @files.readme or raise ActiveRecord::RecordNotFound
    entry = @files.entry(item.name) or raise ActiveRecord::RecordNotFound
    @text = text_from(@files.read(entry, limit: MAX_TEXT_BYTES)).to_s
    @html = render_markdown(@text) if item.markdown?
    sandbox_response
    render layout: false
  end

  private

  def set_files
    @capture = Capture.includes(:archive, artifacts: { file_attachment: :blob }).find_by_public_param!(params[:capture_id])
    @archive = @capture.archive
    authorize @archive, :show?
    @files = RepositoryFiles.new(@capture)
    raise ActiveRecord::RecordNotFound unless @files.available?
  end

  def set_entry
    @name = params[:name].to_s
    @path = RepositoryFiles.path_of(@name)
    raise ActiveRecord::RecordNotFound if @path.empty?

    @entry = @files.entry(@name) or raise ActiveRecord::RecordNotFound
  end

  def extension
    File.extname(@path).downcase
  end

  # The file as UTF-8 text with \n line ends, or nil for a binary file.
  def text_from(content)
    return nil if content.byteslice(0, BINARY_PEEK_BYTES).include?("\0")

    content.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF".b.force_encoding(Encoding::UTF_8)).scrub.gsub(/\r\n?/, "\n")
  end

  # Nil when the parser refuses the document. The frame then shows the source.
  def render_markdown(text)
    RepositoryMarkdown.call(text)
  rescue ArgumentError => e
    logger.warn("readme: not rendered (#{e.message})")
    nil
  end

  def render_too_large
    render plain: "This file is too large to open here. Download the zip of the repository.", status: :content_too_large
  end

  def render_unreadable(error)
    render plain: "Stash cannot read this file from the zip. #{error.message}", status: :unprocessable_content
  end
end
