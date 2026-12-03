module MolliePay
  class Payment < ApplicationRecord
    include MolliePay::Syncable

    STATUSES = %w[ open pending authorized paid failed canceled expired ].freeze
    SEQUENCE_TYPES = %w[ oneoff first recurring ].freeze
    ALLOWED_FROM = {
      "open"       => [].freeze,
      "pending"    => %w[ open ].freeze,
      "authorized" => %w[ open pending ].freeze,
      "paid"       => %w[ open pending authorized ].freeze,
      "failed"     => %w[ open pending authorized ].freeze,
      "canceled"   => %w[ open pending authorized ].freeze,
      "expired"    => %w[ open pending authorized ].freeze
    }.freeze
    TIMESTAMP_COLUMNS = {
      "paid"       => :paid_at,
      "authorized" => :authorized_at,
      "failed"     => :failed_at,
      "canceled"   => :canceled_at,
      "expired"    => :expired_at
    }.freeze
    TRACKED_AMOUNT_FIELDS = %i[
      amount_refunded
      amount_remaining
      amount_captured
      amount_charged_back
    ].freeze

    belongs_to :customer
    belongs_to :subscription, optional: true
    belongs_to :mandate,      optional: true
    has_many   :refunds,      dependent: :destroy
    has_many   :chargebacks,  dependent: :destroy

    # amount_remaining uses nil-semantics: nil = "never fetched from Mollie",
    # 0 = "fully captured/refunded". Only populated when Mollie includes the field.

    validates :mollie_id,     uniqueness: true, allow_nil: true
    validates :status,        inclusion: { in: STATUSES }
    validates :sequence_type, inclusion: { in: SEQUENCE_TYPES }
    validates :amount,        presence: true
    validates :amount,        numericality: { greater_than_or_equal_to: 0 }, if: :first_payment?
    validates :amount,        numericality: { greater_than: 0 }, unless: :first_payment?
    validate  :amount_within_precision
    validates :currency,      presence: true

    scope :paid,           -> { where(status: "paid") }
    scope :failed,         -> { where(status: "failed") }
    scope :open,           -> { where(status: "open") }
    scope :authorized,     -> { where(status: "authorized") }
    scope :recurring,      -> { where(sequence_type: "recurring") }
    scope :first_payments, -> { where(sequence_type: "first") }

    def self.record_from_mollie(mp, expected_version: UNTRACKED)
      customer = Customer.includes(:owner).find_by!(mollie_id: mp.customer_id)
      payment = find_or_initialize_by(mollie_id: mp.id)
      previous_amount_charged_back = nil

      payment, outcome = sync_from_mollie(
        payment,
        target_status:          mp.status,
        attributes:             mollie_attributes(mp, customer),
        coalesce_attributes:    ->(record) {
          mollie_coalesce_attributes(
            mp,
            customer:                 customer,
            existing_subscription_id: record.subscription_id,
            existing_mandate_id:      record.mandate_id
          )
        },
        insert_attributes:      -> { insert_redirect_id_attributes(mp) },
        association_attributes: { customer: customer },
        expected_version:       expected_version
      ) do |existing|
        previous_amount_charged_back = existing.amount_charged_back
      end

      case outcome
      when :inserted
        payment.notify_billable(mp, status: mp.status) if mp.status != "open"
        SyncChargebacksJob.perform_later(payment) if payment.amount_charged_back != 0
      when :transitioned
        payment.notify_billable(mp, status: mp.status)
        SyncChargebacksJob.perform_later(payment) if payment.amount_charged_back != previous_amount_charged_back
      when :updated
        Mandate.refresh_pending_from_mollie_payment(payment, mp) if mp.status == "paid" && payment.first_payment?
        SyncChargebacksJob.perform_later(payment) if payment.amount_charged_back != previous_amount_charged_back
      end

      payment
    end

    def self.synced_with_mollie?(payment, mp, customer:)
      return false unless STATUSES.include?(mp.status)
      return true if strictly_stale?(payment.status, mp.status)
      return false if payment.status != mp.status
      return false if mp.status == "paid" && payment.first_payment?

      coalesce = mollie_coalesce_attributes(
        mp,
        customer:                 customer,
        existing_subscription_id: payment.subscription_id,
        existing_mandate_id:      payment.mandate_id
      )

      attributes_match?(payment, mollie_attributes(mp, customer)) &&
        coalesce_attributes_settled?(payment, coalesce)
    end

    def notify_billable(mollie_payment = nil, status: self.status)
      billable = customer.owner

      hook = case status
      when "paid"
        if first_payment?
          Mandate.record_from_mollie_payment(self, mollie_payment)
          :on_mollie_first_payment_paid
        elsif recurring?
          :on_mollie_subscription_charged
        else
          :on_mollie_payment_paid
        end
      when "authorized" then :on_mollie_payment_authorized
      when "failed"     then :on_mollie_payment_failed
      when "canceled"   then :on_mollie_payment_canceled
      when "expired"    then :on_mollie_payment_expired
      end

      NotifyBillableJob.perform_later(billable, hook, self) if hook
    end

    def mark_canceled!
      conditional_sync_update!(
        from_status:         ALLOWED_FROM.fetch("canceled"),
        attributes:          { status: "canceled" },
        coalesce_attributes: { canceled_at: Time.current }
      )
      self
    end

    def attach_checkout_url!(checkout_url)
      return self if checkout_url.blank?

      conditional_sync_update!(
        scope:               self.class.where(id: id, checkout_url: nil),
        coalesce_attributes: { checkout_url: checkout_url }
      )
      self
    end

    def attach_mandate!(mandate)
      return self if mandate.nil?
      raise MolliePay::Error, "Mandate must be persisted" unless mandate.persisted?
      raise MolliePay::Error, "Mandate does not belong to this customer" unless mandate.customer_id == customer_id
      return self if mandate_id_in_database == mandate.id

      conditional_sync_update!(
        scope:               self.class.where(id: id, mandate_id: nil),
        coalesce_attributes: { mandate_id: mandate.id }
      )
      self
    end

    def mollie_record
      Mollie::Payment.get(mollie_id)
    end

    def paid?
      status == "paid"
    end

    def failed?
      status == "failed"
    end

    def first_payment?
      sequence_type == "first"
    end

    def recurring?
      sequence_type == "recurring"
    end

    # Mollie expects amount as { currency: "EUR", value: "10.00" }
    def mollie_amount
      MolliePay.mollie_amount(amount, currency: currency)
    end

    private_class_method def self.mollie_attributes(mp, customer)
      attrs = {
        customer_id:   customer.id,
        amount:        mollie_value_to_decimal(mp.amount),
        currency:      mp.amount.currency,
        sequence_type: mp.sequence_type.presence || "oneoff"
      }

      TRACKED_AMOUNT_FIELDS.each do |field|
        value = mp.public_send(field)
        attrs[field] = mollie_value_to_decimal(value) if value
      end

      attrs
    end

    private_class_method def self.mollie_coalesce_attributes(mp, customer:, existing_subscription_id:, existing_mandate_id:)
      coalesce = {}

      timestamp_column = TIMESTAMP_COLUMNS[mp.status]
      coalesce[timestamp_column] = Time.current if timestamp_column

      created_at_mollie = mp.try(:created_at)
      coalesce[:created_at_mollie] = created_at_mollie if created_at_mollie.present?

      if mp.subscription_id.present? && existing_subscription_id.nil?
        subscription_id = Subscription.where(mollie_id: mp.subscription_id).pick(:id)
        coalesce[:subscription_id] = subscription_id if subscription_id
      end

      mollie_mandate_id = mp.try(:mandate_id)
      if mollie_mandate_id.present? && existing_mandate_id.nil?
        mandate_id = Mandate.where(customer_id: customer.id, mollie_id: mollie_mandate_id).pick(:id)
        coalesce[:mandate_id] = mandate_id if mandate_id
      end

      coalesce
    end

    # Reuse the UUIDv7 Billable#create_mollie_payment embedded in
    # default_redirect_path when a fast webhook inserts the payment first,
    # so checkout returns to the persisted payment's ID.
    private_class_method def self.insert_redirect_id_attributes(mp)
      redirect_payment_id = MolliePay.configuration.payment_id_from_redirect_url(mp.try(:redirect_url))
      if redirect_payment_id && !exists?(id: redirect_payment_id)
        { id: redirect_payment_id }
      else
        {}
      end
    end
  end
end
