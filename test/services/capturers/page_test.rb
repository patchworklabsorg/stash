require "test_helper"

# The page capturer against a fake browser: no Chromium runs in the tests. The fake records
# every CDP command, navigation, script and scroll in order, and writes empty files where the
# real browser would.
class Capturers::PageTest < ActiveSupport::TestCase
  class FakeNetwork
    Response = Struct.new(:status, :headers)
    # The HTTP status and the headers of the last document of the main frame.
    attr_accessor :status, :headers

    def response = status && Response.new(status, headers)

    def initialize(idle)
      @status = 200
      @idle = idle
    end

    # Ferrum answers false at the deadline; it does not raise.
    def wait_for_idle(timeout:) = @idle

    # No responses recorded: the view gets nothing beyond the MHTML.
    def traffic = []
  end

  class FakeFrame
    def initialize(page) = @page = page
    def execute(script) = @page.execute(script)
  end

  class FakePage
    attr_reader :events, :network
    attr_accessor :scroll_y, :text

    def initialize(height:, idle: true, frames: 1)
      @height = height
      @events = []
      @network = FakeNetwork.new(idle)
      @frames = Array.new(frames) { FakeFrame.new(self) }
      @scroll_y = nil
    end

    def command(name, **params)
      @events << [ :command, name, params ]
      name == "Page.captureScreenshot" ? { "data" => Base64.strict_encode64("png") } : {}
    end

    def go_to(url) = @events << [ :go_to, url ]
    def title = "A page"
    def frames = @frames

    def evaluate(script, **)
      @events << [ :evaluate, script ]
      case script
      when /scrollHeight/ then @height
      when /innerText/ then @text
      when /fonts.status/ then "loaded"
      when /scrollY/ then @scroll_y || scrolls.last
      else true
      end
    end

    def execute(script)
      if script.include?("scrollTo")
        @events << [ :scroll, script[/top: (\d+)/, 1].to_i ]
      else
        @events << [ :execute, script ]
      end
    end

    def mhtml(path:) = write(path)
    def pdf(path:, **) = write(path)

    def scrolls = @events.filter_map { |event| event[1] if event[0] == :scroll }
    def commands = @events.filter_map { |event| event[1] if event[0] == :command }
    def screenshot_clip = @events.find { |event| event[0] == :command && event[1] == "Page.captureScreenshot" }&.dig(2, :clip)

    private

    def write(path)
      File.write(path, "x")
      @events << [ :write, File.basename(path) ]
    end
  end

  class FakeBrowser
    attr_reader :quit_called

    def initialize(page)
      @page = page
    end

    def create_page = @page
    def quit = @quit_called = true
  end

  setup do
    @archive = create_archive(url: "https://example.org/story")
    @capture = @archive.captures.create!(method_name: "page", status: "running", position: 0)
    @workdir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@workdir)
  end

  def run_capture(page)
    browser = FakeBrowser.new(page)
    outputs = nil
    stub_method(Capturers::Page, :new_browser, browser) do
      stub_method(Capturers::Page, :sleep_for, ->(_seconds) { }) do
        outputs = Capturers::Page.new(@capture, @workdir).call
      end
    end
    assert browser.quit_called, "the browser is closed"
    outputs
  end

  test "asks for reduced motion and fast animations before the page loads" do
    page = FakePage.new(height: 900)
    run_capture(page)

    first_navigation = page.events.index { |event| event[0] == :go_to }
    before = page.events.first(first_navigation)
    assert_includes before, [ :command, "Emulation.setEmulatedMedia", { features: [ { name: "prefers-reduced-motion", value: "reduce" } ] } ]
    assert_includes before, [ :command, "Animation.setPlaybackRate", { playbackRate: 50 } ]
  end

  test "walks the page one viewport at a time, instantly, and returns to the top" do
    page = FakePage.new(height: 3000)
    run_capture(page)

    assert_equal [ 900, 1800, 2700, 3600, 0 ], page.scrolls
    assert_includes @capture.log, "scrolling 3000px in 4 steps"
    assert_includes @capture.log, "page is 3000px tall after the scroll"
  end

  test "caps the walk on a very long page, and the screenshot at the Chromium limit" do
    page = FakePage.new(height: 900 * 500)
    run_capture(page)

    assert_equal Capturers::Page::SCROLL_STEPS + 1, page.scrolls.size
    assert_equal 0, page.scrolls.last
    assert_equal 16_384, page.screenshot_clip[:height]
    assert_includes @capture.log, "the screenshot is cut at 16384px of 450000px"
  end

  test "stops the walk when the window does not scroll" do
    page = FakePage.new(height: 5000)
    page.scroll_y = 0
    run_capture(page)

    assert_equal [ 900, 0 ], page.scrolls
    assert_includes @capture.log, "the page did not scroll"
  end

  test "pauses media and stops animation frames in every frame after the walk and before the files" do
    page = FakePage.new(height: 1800, frames: 2)
    run_capture(page)

    freezes = page.events.each_index.select { |i| page.events[i][0] == :execute && page.events[i][1].include?("requestAnimationFrame") }
    last_scroll = page.events.rindex { |event| event[0] == :scroll }
    first_write = page.events.index { |event| event[0] == :write }
    assert_equal 2, freezes.size, "one freeze per frame"
    assert_operator last_scroll, :<, freezes.first
    assert_operator freezes.last, :<, first_write
    assert_includes page.events[freezes.first][1], "media.pause()"
    assert_includes page.events, [ :command, "Animation.setPlaybackRate", { playbackRate: 0 } ]
  end

  test "writes the three files and returns them in role order" do
    outputs = run_capture(FakePage.new(height: 900))

    assert_equal %w[original screenshot rendition], outputs.map(&:role)
    assert_equal %w[page.mhtml page.png page.pdf], outputs.map { |o| File.basename(o.path) }
    assert_equal "png", File.read(File.join(@workdir, "page.png"))
    assert_equal({ x: 0, y: 0, width: 1440, height: 900, scale: 1 }, FakePage.new(height: 900).then { |p| run_capture(p); p.screenshot_clip })
  end

  test "stores the visible text after the walk as a metadata file" do
    page = FakePage.new(height: 1800)
    page.text = "A story\r\n\u0000It begins.\n"
    outputs = run_capture(page)

    text = outputs.last
    assert_equal [ "metadata", "page.txt", "text/plain" ], [ text.role, text.filename, text.content_type ]
    assert_equal "A story\nIt begins.", File.read(text.path)
    read = page.events.index { |event| event[0] == :evaluate && event[1].include?("innerText") }
    assert_operator page.events.rindex { |event| event[0] == :scroll }, :<, read
  end

  test "a page with no text, or one that answers something else, gets no text file" do
    [ " \n", nil, { "a" => 1 } ].each do |answer|
      page = FakePage.new(height: 900)
      page.text = answer
      assert_equal %w[original screenshot rendition], run_capture(page).map(&:role)
    end
    assert_includes @capture.log, "no text: the page shows none"
  end

  test "text that cannot be read costs the text file and nothing else" do
    page = FakePage.new(height: 900)
    page.define_singleton_method(:evaluate) do |script, **|
      raise Ferrum::BrowserError.new({ "message" => "Target crashed" }) if script.include?("innerText")

      super(script)
    end
    assert_equal %w[original screenshot rendition], run_capture(page).map(&:role)
    assert_not_includes @capture.log, "(second try)"
  end

  test "a page that hangs is asked for one response body, not for all of them" do
    asked = 0
    body = -> { asked += 1; raise Ferrum::TimeoutError }
    response = Struct.new(:status, :content_type, :url).new(200, "image/png", "https://example.org/a.png")
    response.define_singleton_method(:body) { body.call }
    page = FakePage.new(height: 900)
    page.network.define_singleton_method(:traffic) { Array.new(5) { Struct.new(:response, :request).new(response, nil) } }

    assert_equal %w[original screenshot rendition], run_capture(page).map(&:role)
    assert_equal 1, asked
    assert_includes @capture.log, "no view: Ferrum::TimeoutError"
  end

  test "a page that answers with an HTTP error fails with its code, and the error carries the files" do
    { 401 => "not_public", 403 => "blocked", 404 => "not_found", 410 => "not_found", 429 => "blocked", 500 => "tool_failed" }.each do |status, code|
      page = FakePage.new(height: 900)
      page.text = "Nothing here"
      page.network.status = status

      error = assert_raises(Capturers::Error) { run_capture(page) }
      assert_equal [ code, status ], [ error.code, error.http_status ]
      assert_includes error.message, "HTTP #{status}"
      assert_equal %w[page.mhtml page.png page.pdf page.txt], error.outputs.map(&:filename)
    end
  end

  test "the status that counts is the one of the last document, not of an anti-bot check before it" do
    page = FakePage.new(height: 900)
    page.network.status = 403
    page.define_singleton_method(:execute) { |script| super(script).tap { network.status = 200 } }

    assert_equal 3, run_capture(page).size
  end

  test "a page with no known status is captured as before" do
    page = FakePage.new(height: 900)
    page.network.status = nil
    assert_equal 3, run_capture(page).size
  end

  # A private repository that pwlbot can read: git and github are done, and the archive must be too.
  test "a 404 for a GitHub repository fails, unless GitHub hides a private one from visitors" do
    @archive.update!(url: "https://github.com/someone/project/blob/main/gone.md")
    [ true, false ].each do |hidden|
      page = FakePage.new(height: 900)
      page.network.status = 404
      stub_method(Github::AccessCheck, :new, Struct.new(:answer) { def hidden_from_visitors?(_url) = answer }.new(hidden)) do
        hidden ? assert_equal(3, run_capture(page).size) : assert_raises(Capturers::NotFound) { run_capture(page) }
      end
    end
  end

  test "an error answer with an empty body fails with the code of its status, and has no files" do
    page = FakePage.new(height: 900)
    page.define_singleton_method(:go_to) do |url|
      network.status = 404
      raise Ferrum::StatusError.new(url, "Request to #{url} failed (net::ERR_HTTP_RESPONSE_CODE_FAILURE)")
    end
    error = assert_raises(Capturers::NotFound) { run_capture(page) }
    assert_nil error.outputs
  end

  test "a page that the egress proxy refused fails with private_address" do
    page = FakePage.new(height: 900)
    page.network.status = 403
    page.network.headers = { "x-stash-refused" => "1" }
    assert_raises(Capturers::PrivateAddress) { run_capture(page) }
  end

  test "tries once more in a new browser when the first one dies" do
    dead = FakePage.new(height: 900)
    dead.define_singleton_method(:go_to) { |_url| raise Ferrum::DeadBrowserError }
    browsers = [ FakeBrowser.new(dead), FakeBrowser.new(FakePage.new(height: 900)) ]
    outputs = nil
    stub_method(Capturers::Page, :new_browser, -> { browsers.shift }) do
      stub_method(Capturers::Page, :sleep_for, ->(_seconds) { }) do
        outputs = Capturers::Page.new(@capture, @workdir).call
      end
    end

    assert_equal 3, outputs.size
    assert_empty browsers, "both browsers were used"
    assert_includes @capture.log, "(second try)"
  end

  test "a renderer crash during the walk is not swallowed, and gets the second try" do
    crashing = FakePage.new(height: 3000)
    crashing.define_singleton_method(:execute) { |_script| raise Ferrum::BrowserError.new({ "message" => "Target crashed" }) }
    browsers = [ FakeBrowser.new(crashing), FakeBrowser.new(FakePage.new(height: 900)) ]
    outputs = nil
    stub_method(Capturers::Page, :new_browser, -> { browsers.shift }) do
      stub_method(Capturers::Page, :sleep_for, ->(_seconds) { }) do
        outputs = Capturers::Page.new(@capture, @workdir).call
      end
    end

    assert_equal 3, outputs.size
    assert_empty browsers
  end

  test "any other browser error fails the capture as a tool failure, once" do
    page = FakePage.new(height: 900)
    page.define_singleton_method(:mhtml) { |path:| raise Ferrum::BrowserError.new({ "message" => "No MHTML for this scheme" }) }

    error = assert_raises(Capturers::ToolFailed) { run_capture(page) }
    assert_includes error.message, "No MHTML for this scheme"
    assert_not_includes @capture.log, "(second try)"
  end

  test "logs when the network never goes idle, and captures as is" do
    outputs = run_capture(FakePage.new(height: 900, idle: false))

    assert_equal 3, outputs.size
    assert_includes @capture.log, "the page kept loading for"
    assert_includes @capture.log, "images kept loading after the scroll"
  end
end
