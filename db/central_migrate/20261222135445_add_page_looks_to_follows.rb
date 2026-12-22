# The change check of a followed page (Follows::Check): when the last daily look at the page started,
# and when a look last found the same text as in the last archive.
class AddPageLooksToFollows < ActiveRecord::Migration[8.1]
  def change
    add_column :follows, :page_looked_at, :datetime
    add_column :follows, :last_unchanged_at, :datetime
  end
end
