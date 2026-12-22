# How the commit of an archive relates to the commit of the archive before it, and the default
# branch it came from (see Archive and Capturers::Git).
class AddHistoryToArchives < ActiveRecord::Migration[8.1]
  def change
    add_column :archives, :previous_revision, :string
    add_column :archives, :history, :string
    add_column :archives, :default_branch, :string
  end
end
