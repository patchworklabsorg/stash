# Whether the original of an archive is still at its URL (Sources::Check). Every archive of one
# normalized URL has the same values. A null source_next_check_at means that no look happened
# yet, so the archives from before this migration are due at once.
class AddSourceStateToArchives < ActiveRecord::Migration[8.1]
  def change
    add_column :archives, :source_state, :string, default: "unknown", null: false
    add_column :archives, :source_checked_at, :datetime
    add_column :archives, :source_state_since, :datetime
    add_column :archives, :source_pending_state, :string
    add_column :archives, :source_next_check_at, :datetime
  end
end
