module MolliePay
  class ProcessWebhookJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5
    retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2
    discard_on Mollie::ResourceNotFoundError

    def perform(mollie_id)
      case mollie_id
      when /\Atr_/  then sync_payment(mollie_id)
      when /\Asub_/ then sync_subscription(mollie_id)
      when /\Are_/  then sync_refund(mollie_id)
      when /\Astl_/ then sync_settlement(mollie_id)
      else
        Rails.logger.warn("[MolliePay] Unknown webhook prefix for mollie_id: #{mollie_id}")
      end
    end

    private

      def sync_payment(mollie_id)
        with_stale_sync_retry do
          expected_version = Payment.where(mollie_id: mollie_id).pick(:sync_version)
          Payment.record_from_mollie(Mollie::Payment.get(mollie_id), expected_version: expected_version)
        end
      rescue ActiveRecord::RecordNotFound
        Rails.logger.info("[MolliePay] Discarding payment webhook — local record not found: #{mollie_id}")
      end

      def sync_subscription(mollie_id)
        with_stale_sync_retry do
          subscription = Subscription.includes(:customer).find_by!(mollie_id: mollie_id)
          expected_version = subscription.sync_version
          ms = Mollie::Customer::Subscription.get(mollie_id, customer_id: subscription.customer.mollie_id)
          Subscription.record_from_mollie(ms, expected_version: expected_version)
        end
      rescue ActiveRecord::RecordNotFound
        Rails.logger.info("[MolliePay] Discarding subscription webhook — local record not found: #{mollie_id}")
      end

      def sync_refund(mollie_id)
        refund = Refund.find_by!(mollie_id: mollie_id)
        Refund.record_from_mollie(
          Mollie::Payment::Refund.get(mollie_id, payment_id: refund.payment.mollie_id)
        )
      rescue ActiveRecord::RecordNotFound
        Rails.logger.info("[MolliePay] Discarding refund webhook — local record not found: #{mollie_id}")
      end

      def sync_settlement(mollie_id)
        settlement = Mollie::Settlement.get(mollie_id)
        ActiveSupport::Notifications.instrument("mollie_pay.settlement_received", settlement: settlement)
      end
  end
end
