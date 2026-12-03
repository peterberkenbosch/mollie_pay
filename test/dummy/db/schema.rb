# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_03_000001) do
  create_table "mollie_pay_chargebacks", id: :string, force: :cascade do |t|
    t.decimal "amount", precision: 15, scale: 4, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.datetime "created_at_mollie"
    t.string "currency", default: "EUR", null: false
    t.string "mollie_id", null: false
    t.string "payment_id", null: false
    t.string "reason"
    t.datetime "reversed_at"
    t.datetime "updated_at", null: false
    t.index ["mollie_id"], name: "index_mollie_pay_chargebacks_on_mollie_id", unique: true
    t.index ["payment_id"], name: "index_mollie_pay_chargebacks_on_payment_id"
  end

  create_table "mollie_pay_customers", id: :string, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "mollie_id", null: false
    t.string "owner_id", null: false
    t.string "owner_type", null: false
    t.datetime "updated_at", null: false
    t.index ["mollie_id"], name: "index_mollie_pay_customers_on_mollie_id", unique: true
    t.index ["owner_type", "owner_id"], name: "index_mollie_pay_customers_on_owner", unique: true
  end

  create_table "mollie_pay_mandates", id: :string, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "customer_id", null: false
    t.datetime "mandated_at"
    t.string "method", null: false
    t.string "mollie_id", null: false
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["customer_id", "status"], name: "index_mollie_pay_mandates_on_customer_id_and_status"
    t.index ["customer_id"], name: "index_mollie_pay_mandates_on_customer_id"
    t.index ["mollie_id"], name: "index_mollie_pay_mandates_on_mollie_id", unique: true
  end

  create_table "mollie_pay_payments", id: :string, force: :cascade do |t|
    t.decimal "amount", precision: 15, scale: 4, default: "0.0", null: false
    t.decimal "amount_captured", precision: 15, scale: 4, default: "0.0"
    t.decimal "amount_charged_back", precision: 15, scale: 4, default: "0.0"
    t.decimal "amount_refunded", precision: 15, scale: 4, default: "0.0"
    t.decimal "amount_remaining", precision: 15, scale: 4
    t.datetime "authorized_at"
    t.datetime "canceled_at"
    t.string "checkout_url"
    t.datetime "created_at", null: false
    t.string "currency", default: "EUR", null: false
    t.string "customer_id", null: false
    t.datetime "expired_at"
    t.datetime "failed_at"
    t.string "mollie_id"
    t.datetime "paid_at"
    t.string "sequence_type", default: "oneoff", null: false
    t.string "status", default: "open", null: false
    t.string "subscription_id"
    t.datetime "updated_at", null: false
    t.integer "sync_version", default: 0, null: false
    t.datetime "created_at_mollie"
    t.string "mandate_id"
    t.index ["customer_id", "status"], name: "index_mollie_pay_payments_on_customer_id_and_status"
    t.index ["customer_id"], name: "index_mollie_pay_payments_on_customer_id"
    t.index ["mandate_id"], name: "index_mollie_pay_payments_on_mandate_id"
    t.index ["mollie_id"], name: "index_mollie_pay_payments_on_mollie_id", unique: true
    t.index ["subscription_id"], name: "index_mollie_pay_payments_on_subscription_id"
  end

  create_table "mollie_pay_refunds", id: :string, force: :cascade do |t|
    t.decimal "amount", precision: 15, scale: 4, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "EUR", null: false
    t.string "mollie_id", null: false
    t.string "payment_id", null: false
    t.datetime "refunded_at"
    t.string "status", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.index ["mollie_id"], name: "index_mollie_pay_refunds_on_mollie_id", unique: true
    t.index ["payment_id"], name: "index_mollie_pay_refunds_on_payment_id"
  end

  create_table "mollie_pay_sales_invoices", id: :string, force: :cascade do |t|
    t.decimal "amount", precision: 15, scale: 4
    t.datetime "created_at", null: false
    t.string "currency"
    t.string "customer_id", null: false
    t.datetime "due_at"
    t.string "invoice_number"
    t.datetime "issued_at"
    t.text "memo"
    t.string "mollie_id", null: false
    t.datetime "paid_at"
    t.string "recipient_identifier"
    t.string "status", default: "draft", null: false
    t.datetime "updated_at", null: false
    t.integer "sync_version", default: 0, null: false
    t.index ["customer_id"], name: "index_mollie_pay_sales_invoices_on_customer_id"
    t.index ["mollie_id"], name: "index_mollie_pay_sales_invoices_on_mollie_id", unique: true
  end

  create_table "mollie_pay_subscriptions", id: :string, force: :cascade do |t|
    t.decimal "amount", precision: 15, scale: 4, default: "0.0", null: false
    t.datetime "canceled_at"
    t.datetime "created_at", null: false
    t.string "currency", default: "EUR", null: false
    t.string "customer_id", null: false
    t.string "interval", null: false
    t.string "mollie_id", null: false
    t.string "name", default: "default", null: false
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.integer "sync_version", default: 0, null: false
    t.index ["customer_id", "name"], name: "idx_mollie_subs_unique_active_per_customer_name", unique: true, where: "status IN ('pending', 'active')"
    t.index ["customer_id", "status"], name: "index_mollie_pay_subscriptions_on_customer_id_and_status"
    t.index ["customer_id"], name: "index_mollie_pay_subscriptions_on_customer_id"
    t.index ["mollie_id"], name: "index_mollie_pay_subscriptions_on_mollie_id", unique: true
  end

  create_table "organizations", id: :string, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "email"
    t.string "name"
    t.datetime "updated_at", null: false
  end

  add_foreign_key "mollie_pay_chargebacks", "mollie_pay_payments", column: "payment_id"
  add_foreign_key "mollie_pay_mandates", "mollie_pay_customers", column: "customer_id"
  add_foreign_key "mollie_pay_payments", "mollie_pay_customers", column: "customer_id"
  add_foreign_key "mollie_pay_payments", "mollie_pay_mandates", column: "mandate_id", on_delete: :nullify
  add_foreign_key "mollie_pay_payments", "mollie_pay_subscriptions", column: "subscription_id"
  add_foreign_key "mollie_pay_refunds", "mollie_pay_payments", column: "payment_id"
  add_foreign_key "mollie_pay_sales_invoices", "mollie_pay_customers", column: "customer_id"
  add_foreign_key "mollie_pay_subscriptions", "mollie_pay_customers", column: "customer_id"
end
