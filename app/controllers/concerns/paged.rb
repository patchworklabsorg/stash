# The page number of a list, from `params[:page]`.
#
# Postgres takes the page number as an OFFSET of type bigint. A number large enough to overflow it
# answered 500 (`PG::NumericValueOutOfRange`), so the number is clamped. The last page of a list
# this large is unreachable anyway: 1,000,000 pages of 25 rows is 25,000,000 archives.
module Paged
  extend ActiveSupport::Concern

  # The largest page number that any list accepts.
  MAX_PAGE = 1_000_000

  private

  def page_number
    params[:page].to_s.to_i.clamp(1, MAX_PAGE)
  end
end
