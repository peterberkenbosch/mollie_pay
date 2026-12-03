module MolliePay
  class Subscription < ApplicationRecord
    include MolliePay::Syncable

    STATUSES                  = %w[ pending active suspended canceled completed ].freeze
    ACTIVE_STATUSES           = %w[ pending active ].freeze
    PAYMENT_PAGE_LIMIT        = 250
    MAX_PAYMENT_SYNC_ATTEMPTS = 3
    ALLOWED_FROM              = {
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

      subscription, outcome = sync_from_mollie(
        subscription,
        target_status:          ms.status,
        attributes:             mollie_attributes(ms, customer),
        coalesce_attributes:    mollie_coalesce_attributes(ms),
        insert_attributes:      { name: ms.metadata&.dig("mollie_pay_name") || "default" },
        association_attributes: { customer: customer },
        expected_version:       expected_version
      )

      if (outcome == :inserted && ms.status != "pending") || outcome == :transitioned
        subscription.notify_billable(status: ms.status)
      end

      subscription
    end

    def self.synced_with_mollie?(subscription, ms, customer:)
      return false unless STATUSES.include?(ms.status)
      return false if ms.customer_id != customer.mollie_id
      return true if strictly_stale?(subscription.status, ms.status)
      return false if subscription.status != ms.status

      attributes_match?(subscription, mollie_attributes(ms, customer)) &&
        coalesce_attributes_settled?(subscription, mollie_coalesce_attributes(ms))
    end

    def notify_billable(status: self.status)
      billable = customer.owner

      hook = case status
      when "canceled"  then :on_mollie_subscription_canceled
      when "suspended" then :on_mollie_subscription_suspended
      when "completed" then :on_mollie_subscription_completed
      end

      NotifyBillableJob.perform_later(billable, hook, self) if hook
    end

    def mark_canceled!
      updated = conditional_sync_update!(
        from_status:         ALLOWED_FROM.fetch("canceled"),
        attributes:          { status: "canceled" },
        coalesce_attributes: { canceled_at: Time.current }
      )
      yield self if updated && block_given?
      self
    end

    def record_swap!(amount:, interval:)
      assign_attributes(amount: amount, interval: interval)
      validate!

      updated = conditional_sync_update!(
        from_status: ACTIVE_STATUSES,
        attributes:  { amount: amount, interval: interval }
      )
      yield self if updated && block_given?
      self
    end

    def sync_with_mollie(expected_version: Syncable::UNTRACKED)
      version = resolve_sync_version(expected_version)
      ms = fetch_mollie_subscription

      if ms.nil?
        Rails.logger.warn("[MolliePay] Subscription #{mollie_id} returned 404 from Mollie — marking canceled locally")
        mark_canceled! { notify_billable(status: "canceled") }
      else
        local_customer = customer
        ensure_persisted_for_sync!
        sync_payments_from_mollie(ms)
        reload

        unless self.class.synced_with_mollie?(self, ms, customer: local_customer)
          self.class.record_from_mollie(ms, expected_version: version)
          reload
        end

        self
      end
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

    private

      def resolve_sync_version(expected_version)
        return expected_version unless expected_version.equal?(Syncable::UNTRACKED)

        version = self.class.uncached { self.class.where(id: id).pick(:sync_version) }
        if version.nil?
          raise ActiveRecord::RecordNotFound, "MolliePay::Subscription##{id} was deleted during sync"
        else
          version
        end
      end

      def fetch_mollie_subscription
        mollie_record
      rescue Mollie::ResourceNotFoundError
        nil
      end

      def ensure_persisted_for_sync!
        unless self.class.uncached { self.class.exists?(id: id) }
          raise ActiveRecord::RecordNotFound, "MolliePay::Subscription##{id} was deleted during sync"
        end
      end

      def sync_payments_from_mollie(ms)
        local_payments = self.class.uncached { Payment.where(subscription_id: id).index_by(&:mollie_id) }
        page = ms.payments(limit: PAYMENT_PAGE_LIMIT)

        while page
          ensure_persisted_for_sync!

          page.each do |mp|
            record_subscription_payment(mp, local_payments[mp.id])
          end

          page = page.links&.dig("next", "href").present? ? page.next : nil
        end
      end

      def record_subscription_payment(mp, local_payment)
        unless local_payment && Payment.synced_with_mollie?(local_payment, mp, customer: customer)
          Payment.record_from_mollie(mp, expected_version: local_payment&.sync_version)
        end
      rescue MolliePay::StaleSyncError
        refetch_subscription_payment(mp.id)
      end

      def refetch_subscription_payment(payment_mollie_id)
        attempts = 0

        MolliePay::ApplicationRecord.uncached do
          begin
            attempts += 1
            expected_version = Payment.where(mollie_id: payment_mollie_id).pick(:sync_version)
            mp = Mollie::Payment.get(payment_mollie_id)
            ensure_persisted_for_sync!
            Payment.record_from_mollie(mp, expected_version: expected_version)
          rescue MolliePay::StaleSyncError
            if attempts < MAX_PAYMENT_SYNC_ATTEMPTS
              retry
            else
              raise
            end
          end
        end
      end

    private_class_method def self.mollie_attributes(ms, customer)
      {
        customer_id: customer.id,
        amount:      mollie_value_to_decimal(ms.amount),
        currency:    ms.amount.currency,
        interval:    ms.interval
      }
    end

    private_class_method def self.mollie_coalesce_attributes(ms)
      ms.status == "canceled" ? { canceled_at: Time.current } : {}
    end
  end
end
