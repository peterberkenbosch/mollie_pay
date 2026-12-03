module MolliePay
  class SyncSubscriptionJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5
    retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2
    discard_on ActiveJob::DeserializationError

    def perform(subscription)
      with_stale_sync_retry do
        reloaded = Subscription.includes(customer: :owner).find(subscription.id)
        reloaded.sync_with_mollie(expected_version: reloaded.sync_version)
      end
    rescue ActiveRecord::RecordNotFound
      Rails.logger.info("[MolliePay] Discarding subscription sync — local record not found: #{subscription.mollie_id}")
    end
  end
end
