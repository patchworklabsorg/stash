# What a follow of a git repository watches for a change: "default" (the head of the default
# branch) or "all" (every branch and tag). See Follow::WATCHES.
class AddWatchToFollows < ActiveRecord::Migration[8.1]
  def change
    add_column :follows, :watch, :string, null: false, default: "default"
  end
end
