require "base64"

module Capturers
  # A rendered web page in headless Chromium, through Ferrum: the MHTML of the page as loaded
  # (original), a full-page PNG (screenshot), a print PDF (rendition) and the visible text
  # (metadata). One browser, one load.
  #
  # The browser runs with no sandbox inside the container (Docker gives the isolation), with a
  # fixed viewport, and with JavaScript on, because most pages are empty without it. It never
  # signs in anywhere and sends no cookies.
  #
  # Many pages draw themselves as the reader scrolls: sections start at opacity 0 and fade in
  # through an IntersectionObserver, images load lazily, animations run for seconds. A capture
  # of the page as first loaded is then mostly blank below the fold. So before the files are
  # written, the capturer asks for reduced motion, runs animations fast, walks the whole page
  # once in viewport steps, returns to the top, and freezes the page. See docs/design.md,
  # "Dynamic pages".
  #
  # A page that answers with an HTTP error is written the same way, and then fails the capture with
  # the files on the error: an error page can be useful, but it is no copy of what was asked for.
  class Page < Base
    VIEWPORT = [ 1440, 900 ].freeze
    LOAD_TIMEOUT = 60
    IDLE_TIMEOUT = 10
    # The walk down the page: at most this many steps of one viewport each, this long apart.
    SCROLL_STEPS = 60
    SCROLL_PAUSE = 0.25
    # Up to this many quarter seconds for the web fonts.
    FONT_WAITS = 20
    # After the walk, time for the last reveals and the images they started.
    SETTLE = 1.0
    # The tallest screenshot: Chromium blanks or clips captures past 16384px, and a feed that
    # grows on every scroll would otherwise ask for one the size of the walk, or more.
    MAX_SCREENSHOT_HEIGHT = 16_384

    def call
      @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      attempts = 0
      begin
        attempts += 1
        @http_status = nil
        log("Chromium: loading #{url}#{" (second try)" if attempts > 1}")
        with_browser { |browser| capture_in(browser) }
      rescue Ferrum::Error => e
        # A heavy page can take the browser or its renderer down once. One more try, in a new
        # browser, when there is time for it.
        retry if crashed?(e) && attempts < 2 && elapsed < Capturers.timeout / 2
        raise
      end

      outputs = [
        output("original", "page.mhtml", content_type: "multipart/related"),
        output("screenshot", "page.png", content_type: "image/png"),
        output("rendition", "page.pdf", content_type: "application/pdf")
      ]
      outputs.insert(1, output("view", "page.html", content_type: "text/html")) if ::File.exist?(path("page.html"))
      outputs << output("metadata", PageText::FILENAME, content_type: "text/plain") if ::File.exist?(path(PageText::FILENAME))
      raise http_failure(outputs) if http_failed?
      outputs
    rescue Ferrum::Error => e
      raise http_failure(nil) if http_failed?
      raise ToolFailed, "Chromium: #{e.class}: #{e.message.to_s.first(300)}"
    end

    # One response from the network is kept for the view up to this size, and all of them up
    # to the total. Fonts and images only; the MHTML already carries the HTML and the CSS.
    VIEW_RESOURCE_BYTES = 5.megabytes
    VIEW_RESOURCES_TOTAL = 60.megabytes
    # No view for a page whose MHTML is larger than this: the view is the MHTML's resources
    # as base64 and the frame loads the whole file into memory to serve it.
    VIEW_MAX_MHTML_BYTES = 50.megabytes
    # The largest canvas drawing kept; a page can make toDataURL answer anything.
    VIEW_CANVAS_BYTES = 5.megabytes
    # The most characters of visible text kept in page.txt.
    TEXT_LIMIT = 2_000_000
    VIEW_TYPES = %r{\A(font/|image/|application/(x-)?font|application/vnd\.ms-fontobject)}

    private

    def capture_in(browser)
      page = browser.create_page
      calm(page)
      open_url(page)
      wait_for_idle(page, "the page kept loading")
      log("title: #{page.title.to_s.first(200)} (#{elapsed}s)")

      height = reveal(page)
      wait_for_idle(page, "images kept loading after the scroll")
      self.class.sleep_for(SETTLE)
      freeze(page)
      # Only now: a page can send the browser on by itself (an anti-bot check, a script that routes
      # a static site), and the files hold the last document.
      read_status(page)

      log("saving the MHTML (#{elapsed}s)")
      page.mhtml(path: path("page.mhtml"))
      log("saving the screenshot (#{elapsed}s)")
      screenshot(page, height)
      log("saving the PDF (#{elapsed}s)")
      page.pdf(path: path("page.pdf"), format: :A4, print_background: true)
      log("saving the text (#{elapsed}s)")
      write_text(page)
      log("saving the view (#{elapsed}s)")
      write_view(page)
      log("done (#{elapsed}s)")
    end

    # An error answer with an empty body gives Chromium no page to show, so the navigation fails.
    def open_url(page)
      page.go_to(url)
    rescue Ferrum::StatusError
      read_status(page)
      raise
    end

    def read_status(page)
      response = page.network.response
      if response && response.headers.to_h.any? { |name, _| name.casecmp?(EgressProxy::REFUSED_HEADER) }
        raise PrivateAddress, "the URL, or a redirect from it, points to a private or internal address"
      end

      @http_status = response&.status
      log("HTTP status: #{@http_status || "none"}")
    end

    # The browser is not signed in, so GitHub answers 404 for a private repository that pwlbot can
    # read. The git and github captures hold that one.
    def http_failed?
      return false if @http_status.to_i < 400
      return true unless @http_status == 404 && ::Github::AccessCheck.new.hidden_from_visitors?(url)

      log("GitHub hides this private repository from visitors, so the 404 is no failure")
      false
    end

    def http_failure(outputs)
      error = Capturers.http_error(@http_status, "the page answered HTTP #{@http_status}#{"; the files hold the error page" if outputs}")
      error.outputs = outputs
      error
    end

    def elapsed
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started).round(1)
    end

    # The browser process died, or the page's renderer crashed and Ferrum lost the target.
    def crashed?(error)
      return true if error.is_a?(Ferrum::DeadBrowserError) || error.is_a?(Ferrum::NoSuchPageError)

      error.message.to_s.match?(/crashed|Inspected target navigated or closed/i)
    end

    # Before the page loads: ask for reduced motion, so pages that honor it skip their
    # entrance animations, and run the ones that remain at 50x so they are over in time.
    def calm(page)
      page.command("Emulation.setEmulatedMedia", features: [ { name: "prefers-reduced-motion", value: "reduce" } ])
      page.command("Animation.enable")
      page.command("Animation.setPlaybackRate", playbackRate: 50)
    rescue Ferrum::Error => e
      raise if crashed?(e)

      log("could not set reduced motion: #{e.message.to_s.first(120)}")
    end

    # Walks down the page one viewport at a time, so observers fire and lazy images load,
    # then returns to the top. Waits for fonts first, so text does not reflow in the capture.
    # Returns the height of the page after the walk.
    def reveal(page)
      wait_for_fonts(page)
      height = page.evaluate("document.documentElement.scrollHeight").to_i
      step = VIEWPORT.last
      steps = [ (height.to_f / step).ceil, SCROLL_STEPS ].min
      log("scrolling #{height}px in #{steps} steps")
      steps.times do |i|
        page.execute("window.scrollTo({ top: #{(i + 1) * step}, left: 0, behavior: \"instant\" })")
        self.class.sleep_for(SCROLL_PAUSE)
        if i.zero? && steps > 1 && page.evaluate("window.scrollY").to_i.zero?
          log("the page did not scroll; an inner element scrolls instead, so the walk reveals nothing")
          break
        end
      end
      page.execute("window.scrollTo({ top: 0, left: 0, behavior: \"instant\" })")
      self.class.sleep_for(SCROLL_PAUSE)
      final = page.evaluate("document.documentElement.scrollHeight").to_i
      log("page is #{final}px tall after the scroll")
      final
    rescue Ferrum::Error => e
      raise if crashed?(e)

      log("the scroll stopped early: #{e.message.to_s.first(120)}")
      height || VIEWPORT.last
    end

    # Stops the page from drawing new frames while the files are written: pauses media, takes
    # away requestAnimationFrame in every frame, and pauses the remaining animations, so a
    # render loop (a WebGL scene, a carousel) keeps its last frame. Without this, a
    # software-rendered WebGL scene made one screenshot take 16 minutes, because every frame
    # it kept drawing had to be composited first.
    FREEZE = <<~JS.freeze
      document.querySelectorAll("video, audio").forEach((media) => { try { media.pause(); } catch (_) {} });
      window.requestAnimationFrame = () => 0;
      window.cancelAnimationFrame = () => {};
    JS

    def freeze(page)
      page.frames.each do |frame|
        frame.execute(FREEZE)
      rescue Ferrum::Error => e
        raise if crashed?(e)
      end
      page.command("Animation.setPlaybackRate", playbackRate: 0)
    rescue Ferrum::Error => e
      raise if crashed?(e)

      log("could not freeze the page: #{e.message.to_s.first(120)}")
    end

    # Up to five seconds for the web fonts, so text does not reflow between the files.
    def wait_for_fonts(page)
      FONT_WAITS.times do
        return if page.evaluate("document.fonts.status") == "loaded"

        self.class.sleep_for(SCROLL_PAUSE)
      end
      log("fonts were still loading after #{FONT_WAITS / 4} seconds; continuing")
    rescue Ferrum::Error => e
      raise if crashed?(e)

      log("could not wait for fonts: #{e.message.to_s.first(120)}")
    end

    # Ferrum answers false when the network is still busy at the deadline; it does not raise.
    def wait_for_idle(page, reason)
      return if page.network.wait_for_idle(timeout: IDLE_TIMEOUT)

      log("#{reason} for #{IDLE_TIMEOUT} seconds; capturing as is")
    end

    # The whole page, as tall as the walk found it, up to the cap. Through the protocol rather
    # than Ferrum's `full: true`, which reads the height again and sets no limit.
    def screenshot(page, height)
      clip_height = [ height, SCROLL_STEPS * VIEWPORT.last, MAX_SCREENSHOT_HEIGHT ].min
      clip_height = VIEWPORT.last if clip_height < VIEWPORT.last
      log("the screenshot is cut at #{clip_height}px of #{height}px") if clip_height < height
      result = page.command("Page.captureScreenshot", format: "png", captureBeyondViewport: true,
        clip: { x: 0, y: 0, width: VIEWPORT.first, height: clip_height, scale: 1 })
      ::File.binwrite(path("page.png"), Base64.decode64(result.fetch("data")))
    end

    # The text a reader sees, after the walk. `innerText` leaves out hidden elements, and also the
    # shadow trees of web components, so the open ones are read after it. Frames are not read.
    VISIBLE_TEXT = <<~JS.freeze
      (() => {
        const parts = [];
        let room = #{TEXT_LIMIT};
        let cut = false;
        const add = (text) => {
          if (typeof text !== "string" || !text) return;
          if (text.length > room) cut = true;
          if (room > 0) parts.push(text.slice(0, room));
          room -= text.length + 1;
        };
        const walk = (root) => {
          for (const element of root.querySelectorAll("*")) {
            if (!element.shadowRoot) continue;
            if (!element.getClientRects().length && getComputedStyle(element).display !== "contents") continue;
            for (const child of element.shadowRoot.childNodes) {
              if (child.nodeType === Node.TEXT_NODE) add(child.data);
              if (child.nodeType !== Node.ELEMENT_NODE || /^(style|script|template|slot)$/.test(child.localName)) continue;
              if (getComputedStyle(child).display !== "none") add(child.innerText);
            }
            walk(element.shadowRoot);
          }
        };
        add(document.body && document.body.innerText);
        walk(document);
        if (cut) parts.push(#{PageText::CUT_MARK.to_json});
        return parts.join("\\n");
      })()
    JS

    # A page with no text (a canvas, an image) gets no page.txt. The MHTML, PNG and PDF are written
    # by now, so any failure, a crash too, costs this file (and the view) and nothing else.
    def write_text(page)
      text = PageText.clean(page.evaluate(VISIBLE_TEXT)).first(TEXT_LIMIT + PageText::CUT_MARK.length + 1)
      return log("no text: the page shows none") if text.empty?

      ::File.write(path(PageText::FILENAME), text)
      log("text: #{text.length} characters#{", cut at the limit" if PageText.cut?(text)}")
    rescue Ferrum::Error => e
      log("no text: #{e.message.to_s.first(120)}")
    end

    # The copy a browser can show (Capturers::Mhtml): the MHTML as one HTML file, with the
    # fonts and images Chromium's MHTML leaves out taken from the network traffic of this load,
    # and each <canvas> replaced by what was drawn on it. A view that cannot be made is logged
    # and skipped; the MHTML, PNG and PDF stand on their own.
    def write_view(page)
      mhtml_bytes = ::File.size(path("page.mhtml"))
      if mhtml_bytes > VIEW_MAX_MHTML_BYTES
        log("no view: the MHTML is #{mhtml_bytes} bytes, more than #{VIEW_MAX_MHTML_BYTES}")
        return
      end

      html = Mhtml.inline(path("page.mhtml"), resources: view_resources(page), canvases: canvas_images(page))
      ::File.write(path("page.html"), html)
      log("view: #{html.bytesize} bytes as one HTML file")
    rescue StandardError => e
      # Any failure here, a hostile stylesheet included, costs the view and nothing else.
      log("no view: #{e.class}: #{e.message.to_s.first(200)}")
    end

    def view_resources(page)
      total = 0
      page.network.traffic.each_with_object({}) do |exchange, resources|
        response = exchange.response
        next unless response&.status == 200 && response.content_type.to_s.match?(VIEW_TYPES)
        next if resources.key?(response.url)

        body = response.body
        next if body.nil? || body.bytesize > VIEW_RESOURCE_BYTES || (total += body.bytesize) > VIEW_RESOURCES_TOTAL

        part = Mhtml::Part.new(location: response.url, content_type: response.content_type, body: body)
        resources[response.url] = part
        # The page names the URL it asked for; a redirect answers from another.
        resources[exchange.request.url] ||= part if exchange.request && exchange.request.url != response.url
      rescue Ferrum::TimeoutError, Ferrum::DeadBrowserError
        # The page is gone or hangs, and each of the other bodies would wait for the whole timeout.
        raise
      rescue Ferrum::Error
        next
      end
    end

    # What each canvas shows, as a PNG data URL, in document order; nil where it cannot be read
    # (a tainted canvas, or WebGL without a kept drawing buffer).
    def canvas_images(page)
      images = Array(page.evaluate(<<~JS))
        Array.from(document.querySelectorAll("canvas")).map((canvas) => {
          try { return canvas.width && canvas.height ? canvas.toDataURL("image/png") : null; } catch (_) { return null; }
        })
      JS
      images.map { |data| data.is_a?(String) && data.start_with?("data:image/") && data.bytesize <= VIEW_CANVAS_BYTES ? data : nil }
    rescue Ferrum::Error
      []
    end

    def with_browser
      browser = self.class.new_browser
      yield browser
    ensure
      browser&.quit
      log("browser closed (#{elapsed}s)") if @started
    end

    # The tests swap this out too, so the walk takes no time there.
    def self.sleep_for(seconds) = sleep(seconds)

    # The tests swap this for a fake browser (stub_method), so no test starts Chromium.
    def self.new_browser
      Ferrum::Browser.new(
        headless: true,
        timeout: LOAD_TIMEOUT,
        process_timeout: 30,
        window_size: VIEWPORT,
        browser_path: ENV["BROWSER_PATH"].presence,
        # SwiftShader draws WebGL in software, so a canvas site renders without a GPU. With
        # disable-gpu instead, WebGL is off and such a page captures as a blank gradient.
        # enable-unsafe-swiftshader is what turns it on since Chromium 128: the shader compiler
        # is not hardened against hostile shaders, and the container is the boundary.
        browser_options: {
          "no-sandbox" => nil, "disable-dev-shm-usage" => nil, "hide-scrollbars" => nil,
          "use-angle" => "swiftshader", "enable-unsafe-swiftshader" => nil,
          # Every request goes through the egress proxy, which refuses private addresses.
          # "<-loopback>" sends localhost through it too, which Chromium skips by default. QUIC
          # and WebRTC's UDP would go around a proxy, so they are off.
          "proxy-server" => EgressProxy.url, "proxy-bypass-list" => "<-loopback>",
          "disable-quic" => nil, "force-webrtc-ip-handling-policy" => "disable_non_proxied_udp"
        }
      )
    end
  end
end
