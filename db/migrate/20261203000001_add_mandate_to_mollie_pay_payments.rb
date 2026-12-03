class AddMandateToMolliePayPayments < ActiveRecord::Migration[8.1]
  def change
    add_reference :mollie_pay_payments, :mandate, type: :string,
      foreign_key: { to_table: :mollie_pay_mandates, on_delete: :nullify }
  end
end
