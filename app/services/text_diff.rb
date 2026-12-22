# The difference between two page texts, as rows for a view. The texts are hostile content: the
# work is done by `diff`, which stays fast on input made to be slow, with a timeout on top.
class TextDiff
  # `kind` is :removed, :added, :same (a line around a change) or :gap (equal lines left out).
  Row = Data.define(:kind, :text)
  KINDS = { "-" => :removed, "+" => :added, " " => :same, "@" => :gap }.freeze
  CONTEXT = 3
  MAX_ROWS = 1_000
  # The most lines of each text that are compared, and the time for it, because a web request waits.
  # A `diff` that must be stopped takes two seconds more.
  MAX_LINES = 50_000
  TIMEOUT = 3.seconds

  attr_reader :rows

  # Raises Capturers::Error when `diff` fails or runs out of time.
  def initialize(before, after)
    @rows = []
    @truncated = false
    @cut = PageText.cut?(before) || PageText.cut?(after)
    compare(first_lines(before), first_lines(after))
  end

  def same?
    rows.empty?
  end

  # True when the texts differ in more rows than MAX_ROWS.
  def truncated?
    @truncated
  end

  # True when a text was too long, so its end is not compared.
  def cut?
    @cut
  end

  private

  def first_lines(text)
    lines = PageText.lines(text).first(MAX_LINES + 1)
    @cut ||= lines.size > MAX_LINES
    lines.first(MAX_LINES)
  end

  def compare(before, after)
    return if before == after

    Dir.mktmpdir("stash-diff-") do |dir|
      ::File.write(::File.join(dir, "before"), before.join("\n") << "\n")
      ::File.write(::File.join(dir, "after"), after.join("\n") << "\n")
      number = 0
      result = Capturers::Subprocess.run("diff", "-a", "-U", CONTEXT, "before", "after", chdir: dir, timeout: TIMEOUT, network: false) do |line|
        number += 1
        # The first two lines name the files.
        add(line) if number > 2
      end
      # diff exits with 1 when the files differ, and with 2 or more when it fails.
      raise Capturers::ToolFailed, "diff failed" unless result.status.exitstatus == 1
    end
  end

  def add(line)
    line = line.dup.force_encoding(Encoding::UTF_8).scrub.chomp
    kind = KINDS[line[0]] or return
    return @truncated = true if rows.size >= MAX_ROWS

    # A gap before the first line says nothing.
    rows << Row.new(kind: kind, text: kind == :gap ? "" : line[1..]) unless kind == :gap && line.start_with?("@@ -1,", "@@ -1 ")
  end
end
