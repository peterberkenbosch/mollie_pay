class AddCreatedAtMollieToMolliePayPayments < ActiveRecord::Migration[8.1]
  def change
    add_column :mollie_pay_payments, :created_at_mollie, :datetime
  end
end
