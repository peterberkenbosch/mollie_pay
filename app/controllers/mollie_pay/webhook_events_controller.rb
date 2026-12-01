module MolliePay
  class WebhookEventsController < ApplicationController
    skip_forgery_protection

    # Without a signing secret an event cannot be verified, so the endpoint
    # acts as if it is not there.
    before_action :require_signing_secret

    def create
      raw_body = request.raw_post
      head :bad_request and return if raw_body.blank?

      verify_signature!(raw_body)

      event = JSON.parse(raw_body)

      if valid_event?(event)
        ProcessWebhookEventJob.perform_later(event)
        head :ok
      else
        head :unprocessable_entity
      end
    rescue JSON::ParserError
      head :bad_request
    rescue MolliePay::InvalidSignature => e
      Rails.logger.warn("[MolliePay] Webhook signature verification failed: #{e.message}")
      head :bad_request
    end

    private

      def require_signing_secret
        head :not_found if MolliePay.configuration.webhook_signing_secrets.nil?
      end

      def verify_signature!(raw_body)
        MolliePay::WebhookSignature.verify!(
          raw_body,
          request.headers["X-Mollie-Signature"],
          MolliePay.configuration.webhook_signing_secrets
        )
      end

      # Mollie's event object always has resource "event" and an id, type and
      # entityId. The type is not checked against a list, so an event type
      # Mollie adds later is still accepted.
      def valid_event?(event)
        event.is_a?(Hash) &&
          event["resource"] == "event" &&
          event.values_at("id", "type", "entityId").all? { |value| value.is_a?(String) && value.present? }
      end
  end
end
