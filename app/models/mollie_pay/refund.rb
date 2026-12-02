module MolliePay
  class Refund < ApplicationRecord
    include MolliePay::Syncable

    STATUSES     = %w[ queued pending processing refunded failed canceled ].freeze
    ALLOWED_FROM = {
      "queued"     => [].freeze,
      "pending"    => %w[ queued ].freeze,
      "processing" => %w[ queued pending ].freeze,
      "refunded"   => %w[ queued pending processing ].freeze,
      "failed"     => %w[ queued pending processing ].freeze,
      "canceled"   => %w[ queued pending processing ].freeze
    }.freeze

    belongs_to :payment

    validates :mollie_id, presence: true, uniqueness: true
    validates :status,    inclusion: { in: STATUSES }
    validates :amount,    presence: true, numericality: { greater_than: 0 }
    validate  :amount_within_precision
    validates :currency,  presence: true

    scope :refunded,    -> { where(status: "refunded") }
    scope :processing,  -> { where(status: "processing") }

    def self.record_from_mollie(mr)
      payment = Payment.includes(customer: :owner).find_by!(mollie_id: mr.payment_id)
      refund = find_or_initialize_by(mollie_id: mr.id)

      if refund.new_record?
        refund.assign_attributes(
          payment:     payment,
          status:      mr.status,
          amount:      mollie_value_to_decimal(mr.amount),
          currency:    mr.amount.currency,
          refunded_at: mr.status == "refunded" ? Time.current : nil
        )

        refund, insert_result = save_new_mollie_record(refund)
        if insert_result == :inserted
          if refund.refunded?
            NotifyBillableJob.perform_later(payment.customer.owner, :on_mollie_refund_processed, refund)
          end
          refund
        else
          sync_existing_refund(refund, mr, payment)
        end
      else
        sync_existing_refund(refund, mr, payment)
      end
    end

    def mollie_record
      Mollie::Payment::Refund.get(mollie_id, payment_id: payment.mollie_id)
    end

    def refunded?
      status == "refunded"
    end

    def mollie_amount
      MolliePay.mollie_amount(amount, currency: currency)
    end

    private_class_method def self.sync_existing_refund(refund, mr, payment)
      attrs = {
        payment_id: payment.id,
        amount:     mollie_value_to_decimal(mr.amount),
        currency:   mr.amount.currency
      }

      refund.assign_attributes(attrs.merge(payment: payment, status: mr.status))
      refund.validate!

      coalesce_attributes = mr.status == "refunded" ? { refunded_at: Time.current } : {}
      outcome = sync_existing_record(
        refund,
        target_status:       mr.status,
        attributes:          attrs,
        coalesce_attributes: coalesce_attributes
      )

      if outcome == :transitioned && refund.refunded?
        NotifyBillableJob.perform_later(payment.customer.owner, :on_mollie_refund_processed, refund)
      end

      refund
    end
  end
end
