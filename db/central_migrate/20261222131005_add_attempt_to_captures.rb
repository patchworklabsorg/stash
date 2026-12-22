# A rerun adds captures with the next attempt number and keeps the earlier ones, so no rerun
# deletes a stored file. A method can now have one capture per attempt. The new unique index comes
# before the old one goes, so a method never lacks one.
class AddAttemptToCaptures < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  # An index build that was cut off leaves an invalid index with the same name, so a second try
  # removes it and builds it again.
  def up
    add_column :captures, :attempt, :integer, default: 1, null: false, if_not_exists: true
    remove_index :captures, %i[archive_id method_name attempt], algorithm: :concurrently, if_exists: true
    add_index :captures, %i[archive_id method_name attempt], unique: true, algorithm: :concurrently
    remove_index :captures, %i[archive_id method_name], algorithm: :concurrently, if_exists: true
  end

  # The old index cannot hold two captures of one method, so an archive with a rerun blocks this.
  def down
    if select_value("SELECT 1 FROM captures WHERE attempt > 1 LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "captures has reruns; the old unique index cannot hold them"
    end

    remove_index :captures, %i[archive_id method_name], algorithm: :concurrently, if_exists: true
    add_index :captures, %i[archive_id method_name], unique: true, algorithm: :concurrently
    remove_index :captures, %i[archive_id method_name attempt], algorithm: :concurrently, if_exists: true
    remove_column :captures, :attempt
  end
end
