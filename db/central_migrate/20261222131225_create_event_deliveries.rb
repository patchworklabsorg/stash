# One event sent to one patch app, and the log of its delivery (see EventDelivery).
class CreateEventDeliveries < ActiveRecord::Migration[8.1]
  def change
    create_table :event_deliveries, id: :uuid do |t|
      # The Weave client_id of the patch app. The endpoint and the secret are in the environment.
      t.string :client_id, null: false
      t.string :event, null: false
      # The exact JSON that is sent, the same on every try.
      t.text :body, null: false
      t.string :state, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      # The HTTP status of the last answer, or null when there was none (then last_error says why).
      t.integer :last_code
      t.string :last_error
      t.datetime :last_attempt_at
      t.datetime :next_attempt_at
      t.timestamps

      t.index :created_at
    end
  end
end
