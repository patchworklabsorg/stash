# The project page finds the archives of one project of one app (Project). The index leaves out the
# archives with no project, and an id longer than Project::MAX_ID, which could pass the size limit
# of an index row and make the insert fail.
class IndexArchivesOnProject < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :archives, "client_id, (reference ->> 'project')", name: :index_archives_on_project,
      where: "char_length(reference ->> 'project') <= 200", algorithm: :concurrently
  end
end
