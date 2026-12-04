module MolliePay
  class Refund < ApplicationRecord
    include MolliePay::Syncable

    STATUSES            = %w[ queued pending processing refunded failed canceled ].freeze
    CANCELABLE_STATUSES = %w[ queued pending ].freeze
    ALLOWED_FROM        = {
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
    scope :canceled,    -> { where(status: "canceled") }

    def self.record_from_mollie(mr)
      payment = Payment.includes(customer: :owner).find_by!(mollie_id: mr.payment_id)
      refund = find_or_initialize_by(mollie_id: mr.id)

      refund, outcome = sync_from_mollie(
        refund,
        target_status:          mr.status,
        attributes:             {
          payment_id: payment.id,
          amount:     mollie_value_to_decimal(mr.amount),
          currency:   mr.amount.currency
        },
        coalesce_attributes:    mr.status == "refunded" ? { refunded_at: Time.current } : {},
        association_attributes: { payment: payment }
      )

      if %i[ inserted transitioned ].include?(outcome) && mr.status == "refunded"
        NotifyBillableJob.perform_later(payment.customer.owner, :on_mollie_refund_processed, refund)
      end

      refund
    end

    def mark_canceled!
      conditional_sync_update!(
        from_status: ALLOWED_FROM.fetch("canceled"),
        attributes:  { status: "canceled" }
      )
      self
    end

    def mollie_record
      Mollie::Payment::Refund.get(mollie_id, payment_id: payment.mollie_id)
    end

    def refunded?
      status == "refunded"
    end

    def canceled?
      status == "canceled"
    end

    def mollie_amount
      MolliePay.mollie_amount(amount, currency: currency)
    end
  end
end
