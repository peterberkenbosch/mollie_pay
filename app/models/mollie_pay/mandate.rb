module MolliePay
  class Mandate < ApplicationRecord
    include MolliePay::Syncable

    STATUSES     = %w[ pending valid invalid ].freeze
    ALLOWED_FROM = {
      "pending" => [].freeze,
      "valid"   => %w[ pending ].freeze,
      "invalid" => %w[ pending valid ].freeze
    }.freeze

    belongs_to :customer
    has_many   :payments, dependent: :nullify

    validates :mollie_id, presence: true, uniqueness: true
    validates :status,    inclusion: { in: STATUSES }
    validates :method,    presence: true

    scope :valid_status, -> { where(status: "valid") }
    scope :pending,      -> { where(status: "pending") }

    def self.record_from_mollie_mandate(mollie_mandate, customer, payment: nil)
      mandate = find_or_initialize_by(mollie_id: mollie_mandate.id)

      mandate, outcome = sync_from_mollie(
        mandate,
        target_status:          mollie_mandate.status,
        attributes:             {
          customer_id: customer.id,
          method:      mollie_mandate.method
        },
        coalesce_attributes:    mollie_mandate.status == "valid" ? { mandated_at: Time.current } : {},
        association_attributes: { customer: customer }
      )

      if payment
        begin
          payment.attach_mandate!(mandate)
        rescue ActiveRecord::RecordNotFound
          nil
        end
      end

      if %i[ inserted transitioned ].include?(outcome) && mollie_mandate.status == "valid"
        NotifyBillableJob.perform_later(customer.owner, :on_mollie_mandate_created, mandate)
      end

      mandate
    end

    def self.record_from_mollie_payment(payment, mollie_payment = nil)
      mollie_payment ||= payment.mollie_record
      mollie_mandate_id = mollie_payment.try(:mandate_id)
      return if mollie_mandate_id.blank?

      customer = payment.customer
      mollie_mandate = Mollie::Customer::Mandate.get(mollie_mandate_id, customer_id: customer.mollie_id)
      mandate = record_from_mollie_mandate(mollie_mandate, customer, payment: payment)
      RefreshPendingMandateJob.perform_later(mandate) if mandate.pending?
      mandate
    end

    # Mollie has no mandate webhooks. A mandate that was still pending when its
    # first payment was paid is re-fetched by RefreshPendingMandateJob, and on
    # later webhooks for that payment when Mollie sends any.
    def self.refresh_pending_from_mollie_payment(payment, mollie_payment)
      mollie_mandate_id = mollie_payment.try(:mandate_id)
      return if mollie_mandate_id.blank?

      if pending.exists?(customer: payment.customer, mollie_id: mollie_mandate_id)
        record_from_mollie_payment(payment, mollie_payment)
      end
    end

    def mollie_record
      Mollie::Customer::Mandate.get(mollie_id, customer_id: customer.mollie_id)
    end

    # Stores a status Mollie reported and returns whether this call moved the
    # mandate to valid. The move is one conditional UPDATE, so when the refresh
    # job and a payment webhook both saw the mandate pending, only one of them
    # fires on_mollie_mandate_created. Mollie never takes a valid mandate back
    # to pending or revives an invalid mandate, so stale answers are ignored.
    def record_status(mollie_status)
      assign_attributes(status: mollie_status)
      validate!

      coalesce_attributes = mollie_status == "valid" ? { mandated_at: Time.current } : {}
      outcome = sync_record_update(
        target_status:       mollie_status,
        coalesce_attributes: coalesce_attributes
      )

      outcome == :transitioned && mollie_status == "valid"
    end

    def mark_invalid!
      conditional_sync_update!(
        from_status: ALLOWED_FROM.fetch("invalid"),
        attributes:  { status: "invalid" }
      )
      self
    end

    def valid_status?
      status == "valid"
    end

    def pending?
      status == "pending"
    end
  end
end
