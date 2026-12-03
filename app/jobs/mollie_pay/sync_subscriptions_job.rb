module MolliePay
  # Mollie sends no webhook when a subscription changes status on its own.
  # Schedule this job (for example nightly) so running subscriptions and any
  # missed subscription payments stay in sync with Mollie.
  class SyncSubscriptionsJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5

    def perform
      Subscription.where(status: Subscription::ACTIVE_STATUSES).select(:id).find_each do |subscription|
        SyncSubscriptionJob.set(queue: queue_name).perform_later(subscription)
      end
    end
  end
end
