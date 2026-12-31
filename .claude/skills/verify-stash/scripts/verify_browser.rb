# frozen_string_literal: true

require "ferrum"

# The commands of a `stash-verify drive` script. Each one works on what a person sees: the text, the
# label of a field, the name of a button. Each action goes to transcript.txt, and a step that fails
# leaves failure.png and failure.txt next to it.
class VerifyBrowser
  WAIT = 15
  # Visible elements by accessible name. A name matches in full, without regard to case or spaces.
  # `within` looks in the smallest rows, cards or forms with that text only, never in what is around them.
  FIND = <<~JS
    function(selector, name, within) {
      const squish = (text) => (text || "").replace(/\\s+/g, " ").trim().toLowerCase();
      const shown = (el) => el.checkVisibility({ visibilityProperty: true, opacityProperty: true });
      const holders = within ? [...document.querySelectorAll("tr, .record, section, .card, form, nav, header, [role=dialog], dialog")]
        .filter((el) => shown(el) && squish(el.innerText).includes(squish(within))) : [document];
      const roots = holders.filter((el) => !holders.some((other) => other !== el && el.contains(other)));
      return roots.flatMap((root) => [...root.querySelectorAll(selector)]).filter((el) => shown(el) &&
        squish(el.getAttribute("aria-label") || el.innerText || el.value) === squish(name));
    }
  JS
  FIELD = <<~JS
    function(name) {
      const squish = (text) => (text || "").replace(/\\s+/g, " ").trim().toLowerCase();
      const fields = [...document.querySelectorAll("input:not([type=hidden]), textarea, select")].filter((el) => el.checkVisibility());
      return fields.filter((el) => squish(el.getAttribute("aria-label")) === squish(name) ||
        [...(el.labels || [])].some((label) => squish(label.innerText).replace(/ \\(optional\\)$/, "") === squish(name)));
    }
  JS

  def initialize(base_url:, dir:, browser_path:)
    @base_url = base_url
    @dir = dir
    @transcript = File.open(File.join(dir, "transcript.txt"), "w")
    @transcript.sync = true
    @questions = []
    @browser = Ferrum::Browser.new(browser_path: browser_path, headless: true, timeout: 20, process_timeout: 30,
      window_size: [ 1280, 900 ])
    @page = @browser.create_page
    # A confirm of Turbo is a dialog of the browser. A person says yes, and the proof shows the question.
    @page.on(:dialog) do |dialog|
      note "dialog: #{dialog.message} -> accepted"
      @questions << dialog.message
      dialog.accept
    end
  end

  def run(code, name)
    instance_eval(code, name)
    note "PASSED"
    true
  rescue StandardError, SyntaxError => e
    note "FAILED: #{e.message.lines.first&.chomp} (#{e.backtrace&.grep(/#{Regexp.escape(name)}/)&.first&.sub(/:in .*/, "")})"
    save_page("failure")
    false
  ensure
    @browser.quit
  end

  # Signs in on the dev sign-in page as "Ada Admin", "Archie Archivist", "Vic Viewer" or "Nora Norole".
  def sign_in(person)
    note "sign in as #{person}"
    @page.cookies.clear
    # Stash takes 20 requests a minute here, and a sign-in is three of them.
    8.times do
      go "/dev/sign_in"
      next pause_sign_in if limited?

      press(find("button", "Sign in", within: person))
      wait("signed in as #{person}") { limited? || !@page.current_url.include?("/dev/sign_in") }
      return unless limited?

      pause_sign_in
    end
    raise "the sign-in page still answers 429"
  end

  # Opens a page. A refusal (403, 404) can be what the script wants to see. A 429 or a 5xx never is.
  def visit(path)
    go path
    note "visit #{path}: HTTP #{@page.network.status}"
    raise "HTTP #{@page.network.status} for #{path}" if limited? || @page.network.status.to_i >= 500
  end

  # Presses a button, a link or a disclosure by its name. `within` is a text of its row, card or form.
  def click(name, within: nil)
    note "click #{name.inspect}#{" in #{within.inspect}" if within}"
    press(find("a, button, summary, [role=button], [role=option]", name, within: within))
  end

  def fill(label, value)
    note "fill #{label.inspect} with #{value.inspect}"
    node = field(label)
    # A date field takes no typed ISO date.
    return set(node, value) if node.attribute(:type) == "date"

    node.focus
    @page.execute("arguments[0].select()", node)
    # As a paste, so a line break goes into a text area and is no press of Enter.
    value.empty? ? node.type(:backspace) : @page.command("Input.insertText", text: value)
  end

  def pick(label, option)
    note "pick #{option.inspect} in #{label.inspect}"
    node = field(label)
    value = @page.evaluate("[...arguments[0].options].find((o) => o.text.trim() === arguments[1])?.value", node, option)
    raise "#{label.inspect} has no option #{option.inspect}" if value.nil?

    set(node, value)
  end

  # Waits until the page shows the text. Capitals and spaces do not matter.
  def see(text, within: WAIT)
    wait("the page shows #{text.inspect}", within) { shows?(text) }
    note "see #{text.inspect}"
  end

  # Waits until the page does not show the text.
  def gone(text, within: WAIT)
    wait("the page does not show #{text.inspect}", within) { !shows?(text) }
    note "gone #{text.inspect}"
  end

  # Fails when the browser did not ask this since the last `asked`.
  def asked(text)
    wait("the browser asked #{text.inspect}") { @questions.any? { |question| squish(question).include?(squish(text)) } }
    @questions.clear
    note "asked #{text.inspect}"
  end

  # Waits until the document in the frame with this title shows the text.
  def see_in_frame(title, text)
    wait("the frame #{title.inspect} shows #{text.inspect}") do
      frame = @page.css("iframe").find { |node| node.attribute(:title) == title }&.frame
      frame && squish(frame.evaluate("document.body.innerText")).include?(squish(text))
    end
    note "see #{text.inspect} in the frame #{title.inspect}"
  end

  # The cells of each row of the table on the page, for a check with `expect`.
  def rows
    @page.evaluate("[...document.querySelectorAll('tbody tr')].map((tr) => [...tr.cells].map((td) => td.innerText.replace(/\\s+/g, ' ').trim()))")
  end

  def expect(what, ok)
    raise "not true: #{what}" unless ok

    note "true: #{what}"
  end

  # Follows a link as a download, with the session of the browser. Saves the file as proof and
  # returns its bytes.
  def download(name, within: nil)
    href = @page.evaluate("arguments[0].href", find("a", name, within: within))
    cookies = @page.cookies.all.values.map { |cookie| "#{cookie.name}=#{cookie.value}" }.join("; ")
    response = nil
    5.times do
      uri = URI(href)
      response = Net::HTTP.get_response(uri, { "Cookie" => cookies })
      break unless response.is_a?(Net::HTTPRedirection)

      href = URI.join(href, response["location"]).to_s
    end
    raise "download #{name.inspect}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    file = "download-#{File.basename(name)}"
    File.binwrite(File.join(@dir, file), response.body)
    note "download #{name.inspect}: #{response.body.bytesize} bytes, saved as #{file}"
    response.body
  end

  # Saves the page as proof: <name>.png, and <name>.txt with the address and the accessibility tree.
  def shot(name)
    save_page(name)
    note "saved #{name}.png and #{name}.txt"
  end

  # The visible text of the page, for a check with `expect`.
  def text = @page.evaluate("document.body.innerText").gsub(/\s+/, " ")

  def path = URI(@page.current_url).request_uri

  def note(text)
    line = "#{Time.now.utc.strftime("%H:%M:%S")} #{text}"
    puts line
    @transcript.puts line
  end

  private

  def limited? = @page.network.status == 429

  def pause_sign_in
    note "HTTP 429: too many sign-ins in this minute, waiting 10 s"
    sleep 10
  end

  def go(path)
    @page.go_to("#{@base_url}#{path}")
  end

  def press(node)
    @page.execute("arguments[0].scrollIntoView({ block: 'center', behavior: 'instant' })", node)
    node.click
  end

  def set(node, value)
    @page.execute(<<~JS, node, value)
      arguments[0].value = arguments[1];
      for (const type of ["input", "change"]) arguments[0].dispatchEvent(new Event(type, { bubbles: true }));
    JS
  end

  def find(selector, name, within: nil)
    one(name) { @page.evaluate(FIND, selector, name, within) }
  end

  def field(label)
    one("the field #{label}") { @page.evaluate(FIELD, label) }
  end

  # Exactly one element. With more, the script has to say which one, so a proof never presses another.
  def one(what)
    found = wait("found #{what.inspect}") { yield.then { |nodes| nodes if nodes.any? } }
    raise "#{found.size} elements match #{what.inspect}: use `within:`" if found.size > 1

    found.first
  end

  def shows?(text) = squish(@page.evaluate("document.body.innerText")).include?(squish(text))

  def squish(text) = text.to_s.gsub(/\s+/, " ").strip.downcase

  # The page can go away under a check (a redirect, a refresh of Turbo), so a browser error means
  # "not yet".
  def wait(what, seconds = WAIT)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      result = begin
        yield
      rescue Ferrum::Error
        nil
      end
      return result if result
      raise "not after #{seconds} s: #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.2
    end
  end

  def save_page(name)
    @page.screenshot(path: File.join(@dir, "#{name}.png"), full: true)
    nodes = @page.command("Accessibility.getFullAXTree")["nodes"].reject { |node| node["ignored"] }
    lines = nodes.filter_map do |node|
      role, label = node.dig("role", "value"), node.dig("name", "value").to_s.strip
      "#{role} #{label.inspect}" unless label.empty? || %w[InlineTextBox StaticText].include?(role)
    end
    File.write(File.join(@dir, "#{name}.txt"), "#{@page.current_url}\n\n#{lines.join("\n")}\n\n#{@page.evaluate("document.body.innerText")}\n")
  rescue Ferrum::Error => e
    note "could not save #{name}: #{e.message}"
  end
end
