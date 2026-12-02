module MolliePay
  # Syncs local records from next-gen webhook events. Only sales invoice events
  # are handled: payments and refunds already sync through classic webhooks,
  # which Mollie still recommends for them. Every other event is logged and
  # ignored, so a type Mollie adds later never fails the job.
  class ProcessWebhookEventJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5
    retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2
    discard_on Mollie::ResourceNotFoundError

    def perform(event)
      case event["type"]
      when /\Asales-invoice\./ then sync_sales_invoice(event["entityId"])
      else
        Rails.logger.info("[MolliePay] Ignoring webhook event: #{event['type']} (#{event['entityId']})")
      end
    end

    private

      # The event carries no customer, so only an invoice the engine stored
      # can be synced. Its current state is fetched from Mollie, as for
      # classic webhooks, rather than read from the event.
      def sync_sales_invoice(mollie_id)
        with_stale_sync_retry do
          invoice = SalesInvoice.includes(customer: :owner).find_by(mollie_id: mollie_id)

          if invoice
            expected_version = invoice.sync_version
            SalesInvoice.record_from_mollie(MolliePay.sales_invoice(mollie_id), invoice.customer, expected_version: expected_version)
          else
            Rails.logger.info("[MolliePay] Discarding sales invoice event, local record not found: #{mollie_id}")
          end
        end
      rescue ActiveRecord::RecordNotFound
        Rails.logger.info("[MolliePay] Discarding sales invoice event, local record not found: #{mollie_id}")
      end
  end
end
