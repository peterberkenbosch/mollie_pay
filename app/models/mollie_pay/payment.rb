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
    has_many   :refunds,      dependent: :destroy
    has_many   :chargebacks,  dependent: :destroy

    # amount_remaining uses nil-semantics: nil = "never fetched from Mollie",
    # 0 = "fully captured/refunded". Only populated when Mollie includes the field.

    validates :mollie_id,     uniqueness: true, allow_nil: true
    validates :status,        inclusion: { in: STATUSES }
    validates :sequence_type, inclusion: { in: SEQUENCE_TYPES }
    validates :amount,        presence: true, numericality: { greater_than: 0 }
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

      if payment.new_record?
        guard_mid_flight_deletion!(expected_version)
        payment, insert_result = create_from_mollie(payment, mp, customer)

        if insert_result == :inserted
          payment.notify_billable(mp) if payment.status != "open"
          Chargeback.sync_for_payment(payment) if payment.amount_charged_back != 0
          payment
        else
          update_from_mollie(payment, mp, customer, expected_version)
        end
      else
        update_from_mollie(payment, mp, customer, expected_version)
      end
    end

    def notify_billable(mollie_payment = nil)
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

    private_class_method def self.create_from_mollie(payment, mp, customer)
      attrs = mollie_attributes(mp, customer).merge(customer: customer, status: mp.status)

      # Reuse the UUIDv7 Billable#create_mollie_payment embedded in
      # default_redirect_path when a fast webhook inserts the payment first,
      # so checkout returns to the persisted payment's ID.
      redirect_payment_id = MolliePay.configuration.payment_id_from_redirect_url(mp.try(:redirect_url))
      attrs[:id] = redirect_payment_id if redirect_payment_id && !exists?(id: redirect_payment_id)

      timestamp_column = TIMESTAMP_COLUMNS[mp.status]
      attrs[timestamp_column] = Time.current if timestamp_column

      if mp.subscription_id.present?
        subscription_id = Subscription.where(mollie_id: mp.subscription_id).pick(:id)
        attrs[:subscription_id] = subscription_id if subscription_id
      end

      payment.assign_attributes(attrs)
      save_new_mollie_record(payment)
    end

    private_class_method def self.update_from_mollie(payment, mp, customer, expected_version)
      previous_amount_charged_back = payment.amount_charged_back
      existing_subscription_id = payment.subscription_id
      attrs = mollie_attributes(mp, customer)

      payment.assign_attributes(attrs.merge(customer: customer, status: mp.status))
      payment.validate!

      outcome = sync_existing_record(
        payment,
        target_status:       mp.status,
        attributes:          attrs,
        coalesce_attributes: mollie_coalesce_attributes(mp, existing_subscription_id: existing_subscription_id),
        expected_version:    expected_version
      )

      case outcome
      when :transitioned
        payment.notify_billable(mp)
        Chargeback.sync_for_payment(payment) if payment.amount_charged_back != previous_amount_charged_back
      when :updated
        Mandate.refresh_pending_from_mollie_payment(payment, mp) if payment.paid? && payment.first_payment?
        Chargeback.sync_for_payment(payment) if payment.amount_charged_back != previous_amount_charged_back
      end

      payment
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

    private_class_method def self.mollie_coalesce_attributes(mp, existing_subscription_id:)
      coalesce = {}

      timestamp_column = TIMESTAMP_COLUMNS[mp.status]
      coalesce[timestamp_column] = Time.current if timestamp_column

      if mp.subscription_id.present? && existing_subscription_id.nil?
        subscription_id = Subscription.where(mollie_id: mp.subscription_id).pick(:id)
        coalesce[:subscription_id] = subscription_id if subscription_id
      end

      coalesce
    end
  end
end
