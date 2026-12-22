require "test_helper"

# The color tokens of app/assets/tailwind/application.css: the contrast of the text, the copies in the
# pages that load no stylesheet, and no color in a view that is not a token.
class LookTest < ActiveSupport::TestCase
  CSS = Rails.root.join("app/assets/tailwind/application.css").read
  TOKENS = CSS.scan(/--color-([\w-]+): (?:light-dark\((#\h+), (#\h+)\)|(#\h+));/)
    .to_h { |name, light, dark, both| [ name, { light: light || both, dark: dark || both } ] }.freeze
  TEXT_PAIRS = %w[quilt paper panel].product(%w[ink ink-soft ink-faint lead]).map(&:reverse) + [
    %w[on-lead lead], %w[on-lead lead-deep], %w[on-shelf shelf], %w[on-shelf-soft shelf], %w[on-shelf shelf-raised],
    %w[ink lead-soft], %w[grape grape-soft], %w[grape paper],
    *%w[success warning danger].flat_map { |tone| [ [ tone, "#{tone}-soft" ], [ tone, "paper" ] ] }
  ]
  TAILWIND_COLORS = /\b(?:bg|text|border|ring|fill|stroke)-(?:slate|gray|zinc|neutral|stone|red|orange|amber|yellow|lime|green|emerald|teal|cyan|sky|blue|indigo|violet|purple|fuchsia|pink|rose)-\d/

  test "text has a contrast of 4.5 on its ground in both themes" do
    TEXT_PAIRS.each do |text, ground|
      %i[light dark].each do |theme|
        ratio = contrast(TOKENS.fetch(text)[theme], TOKENS.fetch(ground)[theme])
        assert_operator ratio, :>=, 4.5, "#{text} on #{ground}, #{theme}"
      end
    end
  end

  test "the error pages have the tokens of the stylesheet" do
    pages = Rails.public_path.glob("*.html")
    assert_equal 6, pages.size
    pages.each do |page|
      light, dark = page.read.split("prefers-color-scheme: dark")
      { light: light, dark: dark }.each do |theme, css|
        copies = css.scan(/--([\w-]+): (#\h+);/)
        assert_operator copies.size, :>=, 8
        copies.each { |name, value| assert_equal TOKENS.fetch(name)[theme], value, "#{name} in #{page.basename}, #{theme}" }
      end
    end
  end

  test "the README frame has only colors of the stylesheet" do
    pairs = Rails.root.join("app/views/repository_files/readme.html.erb").read.scan(/light-dark\((#\h+), (#\h+)\)/)
    assert_not_empty pairs
    pairs.each { |light, dark| assert_includes TOKENS.values, { light: light, dark: dark } }
  end

  test "views and helpers use tokens for color" do
    Rails.root.glob("app/{views,helpers,javascript}/**/*.{erb,rb,js}").each do |file|
      assert_no_match TAILWIND_COLORS, file.read, file.to_s
    end
  end

  private

  def contrast(one, other)
    light, dark = [ luminance(one), luminance(other) ].sort.reverse
    (light + 0.05) / (dark + 0.05)
  end

  def luminance(hex)
    red, green, blue = hex.delete("#").scan(/../).map do |part|
      value = part.hex / 255.0
      value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055)**2.4
    end
    (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
  end
end
