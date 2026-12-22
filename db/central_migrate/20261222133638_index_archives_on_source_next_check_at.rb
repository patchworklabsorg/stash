# SourcesJob finds the sources that are due with this index.
class IndexArchivesOnSourceNextCheckAt < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :archives, :source_next_check_at, algorithm: :concurrently, if_not_exists: true
  end
end
