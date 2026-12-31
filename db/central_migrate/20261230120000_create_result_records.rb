# What a patch app keeps of a completed project for its staff: the list of files, never the files (ResultRecord).
class CreateResultRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :result_records, id: :uuid do |t|
      # The Weave client_id of the patch app, and the app's own project id. Together they are the key.
      t.string :client_id, null: false
      t.string :project, null: false, limit: 200
      # The app's page of the results. The app checks who opens it.
      t.string :url, null: false, limit: 2048
      t.jsonb :reference, null: false, default: {}
      # [{ "name", "size_bytes", "sha256" }]
      t.jsonb :files, null: false, default: []
      t.integer :files_count, null: false, default: 0
      t.bigint :total_bytes, null: false, default: 0
      t.timestamps

      t.index [ :client_id, :project ], unique: true
      t.index :created_at
    end
  end
end
