require "test_helper"

class ApplicationHelperTest < ActiveSupport::TestCase
  test "every kind has an icon" do
    Archive::KINDS.each do |kind|
      assert_match %r{<svg.*</svg>#{kind}</span>}m, ApplicationController.helpers.kind_badge(kind)
    end
  end
end
