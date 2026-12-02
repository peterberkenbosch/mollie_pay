class AddSyncVersionToMolliePayTables < ActiveRecord::Migration[8.1]
  TABLES = %i[
    mollie_pay_payments
    mollie_pay_subscriptions
    mollie_pay_sales_invoices
  ].freeze

  def change
    TABLES.each do |table|
      add_column table, :sync_version, :integer, default: 0, null: false
    end
  end
end
