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

    validates :mollie_id, presence: true, uniqueness: true
    validates :status,    inclusion: { in: STATUSES }
    validates :method,    presence: true

    scope :valid_status, -> { where(status: "valid") }
    scope :pending,      -> { where(status: "pending") }

    def self.record_from_mollie_mandate(mollie_mandate, customer)
      mandate = find_or_initialize_by(mollie_id: mollie_mandate.id)

      if mandate.new_record?
        mandate.assign_attributes(
          customer:    customer,
          status:      mollie_mandate.status,
          method:      mollie_mandate.method,
          mandated_at: mollie_mandate.status == "valid" ? Time.current : nil
        )

        mandate, insert_result = save_new_mollie_record(mandate)
        if insert_result == :inserted
          if mandate.valid_status?
            NotifyBillableJob.perform_later(customer.owner, :on_mollie_mandate_created, mandate)
          end
          mandate
        else
          sync_existing_mandate(mandate, mollie_mandate, customer)
        end
      else
        sync_existing_mandate(mandate, mollie_mandate, customer)
      end
    end

    def self.record_from_mollie_payment(payment, mollie_payment = nil)
      mollie_payment ||= payment.mollie_record
      return unless mollie_payment.mandate_id

      customer = payment.customer
      mollie_mandate = Mollie::Customer::Mandate.get(mollie_payment.mandate_id, customer_id: customer.mollie_id)
      mandate = record_from_mollie_mandate(mollie_mandate, customer)
      RefreshPendingMandateJob.perform_later(mandate) if mandate.pending?
      mandate
    end

    # Mollie has no mandate webhooks. A mandate that was still pending when its
    # first payment was paid is re-fetched by RefreshPendingMandateJob, and on
    # later webhooks for that payment when Mollie sends any.
    def self.refresh_pending_from_mollie_payment(payment, mollie_payment)
      if pending.exists?(customer: payment.customer, mollie_id: mollie_payment.mandate_id)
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
      outcome = self.class.sync_existing_record(
        self,
        target_status:       mollie_status,
        attributes:          {},
        coalesce_attributes: coalesce_attributes
      )

      outcome == :transitioned && valid_status?
    end

    def mark_invalid!
      sql = self.class.build_sync_update_sql(attributes: { status: "invalid" })
      self.class.where(id: id, status: ALLOWED_FROM.fetch("invalid")).update_all(sql)
      reload
    end

    def valid_status?
      status == "valid"
    end

    def pending?
      status == "pending"
    end

    private_class_method def self.sync_existing_mandate(mandate, mollie_mandate, customer)
      attrs = {
        customer_id: customer.id,
        method:      mollie_mandate.method
      }

      mandate.assign_attributes(attrs.merge(customer: customer, status: mollie_mandate.status))
      mandate.validate!

      coalesce_attributes = mollie_mandate.status == "valid" ? { mandated_at: Time.current } : {}
      outcome = sync_existing_record(
        mandate,
        target_status:       mollie_mandate.status,
        attributes:          attrs,
        coalesce_attributes: coalesce_attributes
      )

      if outcome == :transitioned && mandate.valid_status?
        NotifyBillableJob.perform_later(customer.owner, :on_mollie_mandate_created, mandate)
      end

      mandate
    end
  end
end
