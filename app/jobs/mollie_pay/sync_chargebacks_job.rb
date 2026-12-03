module MolliePay
  # Reconciles chargebacks for a payment asynchronously after Payment.record_from_mollie
  # persists an amount_charged_back change, so transient Mollie API errors retry
  # independently without being skipped by payment convergence checks.
  class SyncChargebacksJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5
    discard_on ActiveJob::DeserializationError
    discard_on Mollie::ResourceNotFoundError

    def perform(payment)
      reloaded = Payment.includes(customer: :owner).find(payment.id)
      Chargeback.sync_for_payment(reloaded)
    rescue ActiveRecord::RecordNotFound
      Rails.logger.info("[MolliePay] Discarding chargeback sync — local payment not found: #{payment.mollie_id}")
    end
  end
end
