# Why a page follow made an archive (Archive::FOLLOW_REASONS): the text changed, or a week passed.
class AddFollowReasonToArchives < ActiveRecord::Migration[8.1]
  def change
    add_column :archives, :follow_reason, :string
  end
end
