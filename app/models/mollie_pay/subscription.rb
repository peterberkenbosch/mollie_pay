module MolliePay
  class Subscription < ApplicationRecord
    include MolliePay::Syncable

    STATUSES        = %w[ pending active suspended canceled completed ].freeze
    ACTIVE_STATUSES = %w[ pending active ].freeze
    ALLOWED_FROM    = {
      "pending"   => [].freeze,
      "active"    => %w[ pending suspended ].freeze,
      "suspended" => %w[ pending active ].freeze,
      "canceled"  => %w[ pending active suspended ].freeze,
      "completed" => %w[ pending active suspended ].freeze
    }.freeze

    belongs_to :customer
    has_many   :payments, dependent: :nullify

    validates :mollie_id, presence: true, uniqueness: true
    validates :status,    inclusion: { in: STATUSES }
    validates :amount,    presence: true, numericality: { greater_than: 0 }
    validate  :amount_within_precision
    validates :currency,  presence: true
    validates :interval,  presence: true
    validates :name,      presence: true

    scope :active,     -> { where(status: "active") }
    scope :pending,    -> { where(status: "pending") }
    scope :suspended,  -> { where(status: "suspended") }
    scope :canceled,   -> { where(status: "canceled") }
    scope :completed,  -> { where(status: "completed") }
    scope :named,      ->(name) { where(name: name) }

    def self.record_from_mollie(ms, expected_version: UNTRACKED)
      customer = Customer.includes(:owner).find_by!(mollie_id: ms.customer_id)
      subscription = find_or_initialize_by(mollie_id: ms.id)

      if subscription.new_record?
        guard_mid_flight_deletion!(expected_version)

        subscription.assign_attributes(
          customer:    customer,
          status:      ms.status,
          amount:      mollie_value_to_decimal(ms.amount),
          currency:    ms.amount.currency,
          interval:    ms.interval,
          canceled_at: ms.status == "canceled" ? Time.current : nil,
          name:        ms.metadata&.dig("mollie_pay_name") || "default"
        )

        subscription, insert_result = save_new_mollie_record(subscription)
        if insert_result == :inserted
          subscription.notify_billable if subscription.status != "pending"
          subscription
        else
          sync_existing_subscription(subscription, ms, customer, expected_version: expected_version)
        end
      else
        sync_existing_subscription(subscription, ms, customer, expected_version: expected_version)
      end
    end

    def notify_billable
      billable = customer.owner

      hook = case status
      when "canceled"  then :on_mollie_subscription_canceled
      when "suspended" then :on_mollie_subscription_suspended
      when "completed" then :on_mollie_subscription_completed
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

    def record_swap!(amount:, interval:)
      assign_attributes(amount: amount, interval: interval)
      validate!

      updated = conditional_sync_update!(
        from_status: ACTIVE_STATUSES,
        attributes:  { amount: amount, interval: interval }
      )
      yield if updated && block_given?
      self
    end

    def mollie_record
      Mollie::Customer::Subscription.get(mollie_id, customer_id: customer.mollie_id)
    end

    def active?
      status == "active"
    end

    def canceled?
      status == "canceled"
    end

    private_class_method def self.sync_existing_subscription(subscription, ms, customer, expected_version:)
      attrs = {
        customer_id: customer.id,
        amount:      mollie_value_to_decimal(ms.amount),
        currency:    ms.amount.currency,
        interval:    ms.interval
      }

      subscription.assign_attributes(attrs.merge(customer: customer, status: ms.status))
      subscription.validate!

      coalesce_attributes = ms.status == "canceled" ? { canceled_at: Time.current } : {}
      outcome = sync_existing_record(
        subscription,
        target_status:       ms.status,
        attributes:          attrs,
        coalesce_attributes: coalesce_attributes,
        expected_version:    expected_version
      )

      subscription.notify_billable if outcome == :transitioned
      subscription
    end
  end
end
