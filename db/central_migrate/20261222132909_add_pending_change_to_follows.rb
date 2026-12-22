# A follow looks at a repository often and archives it when the pushes stop, so it keeps the
# change it saw and has not archived yet (Follows::Check).
class AddPendingChangeToFollows < ActiveRecord::Migration[8.1]
  def change
    # The changed fingerprint, and when a look first saw this value.
    add_column :follows, :pending_fingerprint, :string
    add_column :follows, :pending_at, :datetime
    # When a look first saw any change since the last archive.
    add_column :follows, :first_change_at, :datetime
    # When the host last gave a fingerprint. Null for a source that never gave one.
    add_column :follows, :fingerprint_read_at, :datetime
  end
end
