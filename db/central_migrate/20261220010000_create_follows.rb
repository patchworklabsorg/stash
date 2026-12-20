# A follow: Stash archives a URL again and again until the follow ends (see Follow). An archive
# that a follow made points to it, and an archive of a git repository keeps the commit it holds.
class CreateFollows < ActiveRecord::Migration[8.1]
  def change
    create_table :follows, id: :uuid do |t|
      t.text :url, null: false
      t.text :normalized_url, null: false
      t.string :host, null: false
      # Who owns the follow: the Weave client_id of a patch app, or "stash" for a follow that an
      # archivist started on a Stash page. Only the owner can stop it through the API.
      t.string :owner, null: false
      # The Weave sub of the archivist who started it, when a person did.
      t.string :requested_by_sub
      t.jsonb :reference, null: false, default: {}
      # reference["project"], copied out for the unique index: one follow per owner, URL and project.
      t.string :reference_key, null: false, default: ""
      t.datetime :ends_at, null: false
      t.datetime :stopped_at
      t.string :stop_reason
      t.datetime :next_check_at, null: false
      t.datetime :last_checked_at
      # What the source looked like at the last archive (for a GitHub repository, its last push).
      t.string :fingerprint
      t.uuid :last_archive_id
      t.integer :archives_count, null: false, default: 0
      t.timestamps

      t.index %i[owner normalized_url reference_key], unique: true, name: :index_follows_identity
      t.index :normalized_url
      t.index :next_check_at, where: "stopped_at IS NULL", name: :index_follows_due
    end

    # safety_assured: new nullable columns and indexes on archives, a small table. Stash is not
    # live under load, and the follow table is new.
    safety_assured do
      add_reference :archives, :follow, type: :uuid, foreign_key: { on_delete: :nullify }, index: true
      add_column :archives, :revision, :string
    end
  end
end
