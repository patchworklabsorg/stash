# The last answer of each check on the admin status page (see StatusReport), one row for each name.
class CreateStatusReports < ActiveRecord::Migration[8.1]
  def change
    create_table :status_reports, id: :uuid do |t|
      t.string :name, null: false, index: { unique: true }
      t.jsonb :data, null: false, default: {}
      t.datetime :reported_at, null: false
    end
  end
end
