class CreateRegistrationRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :registration_requests do |t|
      t.string :name, null: false
      t.string :email, null: false
      t.string :department, null: false
      t.string :role, null: false
      t.string :password_digest, null: false
      t.string :status, null: false, default: "pending"
      t.datetime :reviewed_at
      t.bigint :reviewed_by_admin_id

      t.timestamps
    end

    add_index :registration_requests, "lower(email)", unique: true, name: "index_registration_requests_on_lower_email"
    add_foreign_key :registration_requests, :users, column: :reviewed_by_admin_id
  end
end
