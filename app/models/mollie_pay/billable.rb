module MolliePay
  module Billable
    extend ActiveSupport::Concern

    included do
      has_one :mollie_customer,
              class_name: "MolliePay::Customer",
              as:          :owner,
              dependent:   :destroy

      has_many :mollie_subscriptions,
               through:    :mollie_customer,
               source:     :subscriptions,
               class_name: "MolliePay::Subscription"

      has_many :mollie_payments,
               through:    :mollie_customer,
               source:     :payments,
               class_name: "MolliePay::Payment"

      has_many :mollie_mandates,
               through:    :mollie_customer,
               source:     :mandates,
               class_name: "MolliePay::Mandate"

      has_many :mollie_sales_invoices,
               through:    :mollie_customer,
               source:     :sales_invoices,
               class_name: "MolliePay::SalesInvoice"
    end

    # === Customer ===

    def mollie_customer!
      mollie_customer || create_mollie_customer_on_mollie
    end

    def mollie_update_customer(name: nil, email: nil, locale: nil, metadata: nil)
      raise MolliePay::Error, "No Mollie customer exists" if mollie_customer.nil?

      params = {}
      params[:name]     = name     if name
      params[:email]    = email    if email
      params[:locale]   = locale   if locale
      params[:metadata] = metadata if metadata
      return mollie_customer if params.empty?

      Mollie::Customer.update(mollie_customer.mollie_id, params)
      mollie_customer
    end

    def mollie_delete_customer
      raise MolliePay::Error, "No Mollie customer exists" if mollie_customer.nil?

      customer = mollie_customer
      Mollie::Customer.delete(customer.mollie_id)
      customer.destroy!
      reset_mollie_customer
      customer
    end

    # === Payments ===

    def mollie_pay_once(amount:, description:, redirect_url: nil, method: nil, metadata: nil,
                        lines: nil, billing_address: nil, shipping_address: nil, capture_mode: nil, locale: nil)
      extra_params = MolliePay.build_payment_params(lines:, billing_address:, shipping_address:, capture_mode:, locale:)
      create_mollie_payment(amount:, description:, redirect_url:, method:, metadata:, sequence_type: "oneoff", extra_params:)
    end

    def mollie_pay_first(amount:, description:, redirect_url: nil, method: nil, metadata: nil)
      create_mollie_payment(amount:, description:, redirect_url:, method:, metadata:, sequence_type: "first")
    end

    # === Mandates ===

    def mollie_create_mandate(method:, consumer_name:, consumer_account:, **options)
      customer = mollie_customer!

      mollie_mandate = Mollie::Customer::Mandate.create(
        customer_id:     customer.mollie_id,
        method:          method,
        consumerName:    consumer_name,
        consumerAccount: consumer_account,
        **options,
        idempotency_key: SecureRandom.uuid
      )

      Mandate.record_from_mollie_mandate(mollie_mandate, customer)
    end

    def mollie_revoke_mandate(mandate)
      verify_mandate_ownership!(mandate)

      Mollie::Customer::Mandate.delete(
        mandate.mollie_id,
        customer_id: mollie_customer.mollie_id
      )
      mandate.mark_invalid!
    end

    # === Subscriptions ===

    def mollie_subscribe(amount:, interval:, description:, start_date: nil, name: "default", mandate: nil)
      mandate_mollie_id = verify_subscription_mandate!(mandate)

      existing = mollie_subscriptions.where(status: Subscription::ACTIVE_STATUSES, name: name).first
      return existing if existing

      customer = mollie_customer!
      params = {
        customer_id: customer.mollie_id,
        amount:      mollie_amount(amount),
        interval:    interval,
        description: description,
        webhook_url: MolliePay.configuration.webhook_url,
        metadata:    { mollie_pay_name: name }
      }
      params[:start_date] = start_date.to_s if start_date
      params[:mandate_id] = mandate_mollie_id if mandate_mollie_id
      ms = Mollie::Customer::Subscription.create(**params, idempotency_key: SecureRandom.uuid)
      Subscription.create!(
        customer:  customer,
        mollie_id: ms.id,
        status:    ms.status,
        amount:    amount,
        currency:  MolliePay.configuration.currency,
        interval:  interval,
        name:      name
      )
    rescue ActiveRecord::RecordNotUnique
      Mollie::Customer::Subscription.cancel(ms.id, customer_id: customer.mollie_id)
      mollie_subscriptions.where(status: Subscription::ACTIVE_STATUSES, name: name).first!
    end

    def mollie_cancel_subscription(name: "default")
      subscription = mollie_subscriptions.where(status: Subscription::ACTIVE_STATUSES).named(name).first
      raise MolliePay::SubscriptionNotFound, "No active subscription" unless subscription

      cancel_subscription_on_mollie(subscription)
      subscription.mark_canceled!
    end

    def mollie_swap_subscription(name: "default", amount: nil, interval: nil)
      subscription = mollie_subscriptions.where(status: Subscription::ACTIVE_STATUSES).named(name).first
      raise MolliePay::SubscriptionNotFound, "No active subscription" unless subscription

      params = {}
      params[:amount]   = mollie_amount(amount) if amount && amount != subscription.amount
      params[:interval] = interval              if interval && interval != subscription.interval
      return subscription if params.empty?

      previous_amount   = subscription.amount
      previous_interval = subscription.interval

      Mollie::Customer::Subscription.update(
        subscription.mollie_id,
        customer_id: mollie_customer.mollie_id,
        **params
      )

      subscription.record_swap!(
        amount:   amount || subscription.amount,
        interval: interval || subscription.interval
      ) do
        on_mollie_subscription_swapped(
          subscription,
          previous_amount: previous_amount,
          previous_interval: previous_interval
        )
      end

      subscription
    end

    def mollie_update_payment(payment, description: nil, redirect_url: nil, metadata: nil)
      verify_payment_ownership!(payment)

      params = {}
      params[:description] = description  if description
      params[:redirectUrl] = redirect_url if redirect_url
      params[:metadata]    = metadata     if metadata
      return payment if params.empty?

      Mollie::Payment.update(payment.mollie_id, params)
      payment
    end

    def mollie_cancel_payment(payment)
      verify_payment_ownership!(payment)

      mollie_payment = Mollie::Payment.get(payment.mollie_id)
      raise MolliePay::PaymentNotCancelable, "Payment #{payment.mollie_id} is not cancelable" unless mollie_payment.cancelable?

      Mollie::Payment.delete(payment.mollie_id)
      payment.mark_canceled!
    end

    # Capture an authorized payment (manual-capture methods such as Billink).
    # Captures the full authorized amount unless `amount` is given. The payment
    # becomes "paid" through the subsequent webhook; nothing is written locally.
    def mollie_capture(payment, amount: nil)
      verify_payment_ownership!(payment)
      verify_payment_authorized!(payment)

      params = { payment_id: payment.mollie_id, idempotency_key: SecureRandom.uuid }
      params[:amount] = mollie_amount(amount) if amount
      Mollie::Payment::Capture.create(**params)
    end

    # Ask Mollie to release an authorization. Mollie processes the release
    # asynchronously; the payment becomes "canceled" through the subsequent
    # webhook, which also fires on_mollie_payment_canceled.
    def mollie_release_authorization(payment)
      verify_payment_ownership!(payment)
      mollie_payment = verify_payment_authorized!(payment)

      mollie_payment.release_authorization(idempotency_key: SecureRandom.uuid)
    end

    def mollie_refund(payment, amount: nil)
      verify_payment_ownership!(payment)
      refund_amount = amount || payment.amount
      mr = Mollie::Payment::Refund.create(
        payment_id:      payment.mollie_id,
        amount:          mollie_amount(refund_amount),
        idempotency_key: SecureRandom.uuid
      )
      Refund.create!(
        payment:  payment,
        mollie_id: mr.id,
        status:    mr.status,
        amount:    refund_amount,
        currency:  payment.currency
      )
    end

    def mollie_cancel_refund(refund)
      refund_mollie_id, payment_mollie_id = verify_refund_ownership!(refund)

      mollie_refund = fetch_mollie_refund(refund_mollie_id, payment_mollie_id)
      if mollie_refund.nil? || mollie_refund.status == "canceled"
        refund.mark_canceled!
      elsif Refund::CANCELABLE_STATUSES.include?(mollie_refund.status)
        Mollie::Payment::Refund.delete(refund_mollie_id, payment_id: payment_mollie_id)
        refund.mark_canceled!
      else
        raise MolliePay::RefundNotCancelable, "Refund #{refund_mollie_id} is not cancelable (status: #{mollie_refund.status})"
      end
    end

    # === State queries ===

    def mollie_subscribed?(name: "default")
      mollie_subscriptions.active.named(name).exists?
    end

    def mollie_mandated?
      mollie_mandates.valid_status.exists?
    end

    def mollie_subscription(name: "default")
      mollie_subscriptions.active.named(name).first
    end

    def mollie_mandate
      mollie_mandates.valid_status.first
    end

    def mollie_payment_methods(**options)
      MolliePay.payment_methods(**options)
    end

    # === Sales Invoices (beta) ===

    def mollie_create_sales_invoice(lines:, status: "draft", recipient: nil, idempotency_key: nil, **options)
      resolved_key = MolliePay.resolve_idempotency_key(idempotency_key, options)
      customer = mollie_customer!
      resolved_recipient = recipient || build_sales_invoice_recipient
      mollie_si = MolliePay.create_sales_invoice(
        status: status,
        recipient: resolved_recipient,
        lines: lines,
        idempotency_key: resolved_key,
        **options
      )
      SalesInvoice.record_created_from_mollie(mollie_si, customer)
    end

    def mollie_mark_invoice_paid(invoice, source: "manual")
      verify_sales_invoice_ownership!(invoice)

      raise MolliePay::InvoiceNotUpdatable, "Only issued invoices can be marked as paid" unless invoice.issued?

      MolliePay.update_sales_invoice(
        invoice.mollie_id,
        status: "paid",
        payment_details: { source: source }
      )

      invoice.mark_paid! do
        on_mollie_sales_invoice_paid(invoice)
      end
    end

    def mollie_sales_invoice(id)
      MolliePay.sales_invoice(id)
    end

    # === Hooks — override these in your model ===

    def on_mollie_payment_paid(payment)             ; end
    def on_mollie_payment_authorized(payment)       ; end
    def on_mollie_payment_failed(payment)           ; end
    def on_mollie_payment_canceled(payment)         ; end
    def on_mollie_payment_expired(payment)          ; end
    def on_mollie_first_payment_paid(payment)       ; end
    def on_mollie_subscription_charged(payment)     ; end
    def on_mollie_subscription_canceled(subscription) ; end
    def on_mollie_subscription_suspended(subscription); end
    def on_mollie_subscription_completed(subscription); end
    def on_mollie_mandate_created(mandate)          ; end
    def on_mollie_refund_processed(refund)          ; end
    def on_mollie_chargeback_received(chargeback)  ; end
    def on_mollie_chargeback_reversed(chargeback)  ; end
    def on_mollie_subscription_swapped(subscription, previous_amount:, previous_interval:) ; end
    def on_mollie_sales_invoice_issued(sales_invoice) ; end
    def on_mollie_sales_invoice_paid(sales_invoice)   ; end

    private

    def verify_mandate_ownership!(mandate)
      raise MolliePay::Error, "Mandate does not belong to this customer" unless mollie_mandates.exists?(id: mandate.id)
    end

    def verify_subscription_mandate!(mandate)
      if mandate.nil?
        raise MolliePay::MandateRequired, "No valid mandate on file" unless mollie_mandated?
        nil
      else
        unless mandate.is_a?(Mandate) && mandate.persisted?
          raise MolliePay::Error, "Mandate does not belong to this customer"
        end

        status, mollie_id = mollie_mandates.where(id: mandate.id).pick(:status, :mollie_id)
        if status.nil?
          raise MolliePay::Error, "Mandate does not belong to this customer"
        elsif status != "valid"
          raise MolliePay::MandateRequired, "Mandate is not valid"
        else
          mollie_id
        end
      end
    end

    def verify_payment_ownership!(payment)
      raise MolliePay::Error, "Payment does not belong to this customer" unless mollie_payments.exists?(id: payment.id)
    end

    def verify_refund_ownership!(refund)
      unless refund.is_a?(Refund) && refund.persisted? && !refund.id_changed?
        raise MolliePay::Error, "Refund does not belong to this customer"
      end

      refund_mollie_id, payment_mollie_id = mollie_payments.joins(:refunds)
        .where(mollie_pay_refunds: { id: refund.id })
        .pick(Refund.arel_table[:mollie_id], Payment.arel_table[:mollie_id])

      if refund_mollie_id.blank? || payment_mollie_id.blank?
        raise MolliePay::Error, "Refund does not belong to this customer"
      else
        [ refund_mollie_id, payment_mollie_id ]
      end
    end

    # Mollie's GET /v2/payments/{paymentId}/refunds/{refundId} documents 404
    # for both unknown IDs and canceled refunds. Confirm the parent payment
    # still exists before treating a 404 as canceled so an API-key or mode
    # mismatch still raises.
    def fetch_mollie_refund(refund_mollie_id, payment_mollie_id)
      Mollie::Payment::Refund.get(refund_mollie_id, payment_id: payment_mollie_id)
    rescue Mollie::ResourceNotFoundError => error
      if mollie_payment_exists?(payment_mollie_id)
        nil
      else
        raise error
      end
    end

    def mollie_payment_exists?(payment_mollie_id)
      Mollie::Payment.get(payment_mollie_id)
      true
    rescue Mollie::ResourceNotFoundError
      false
    end

    # Fetches the live payment so a delayed webhook cannot allow or block the
    # operation wrongly.
    def verify_payment_authorized!(payment)
      mollie_payment = payment.mollie_record
      raise MolliePay::PaymentNotAuthorized, "Payment #{payment.mollie_id} is not authorized" unless mollie_payment.authorized?

      mollie_payment
    end

    def create_mollie_payment(amount:, description:, redirect_url:, method:, metadata:, sequence_type:, extra_params: {})
      customer = mollie_customer!

      payment = Payment.new(
        id:            SecureRandom.uuid_v7,
        customer:      customer,
        amount:        amount,
        currency:      MolliePay.configuration.currency,
        sequence_type: sequence_type
      )
      payment.validate!

      resolved_redirect_url = redirect_url || MolliePay.configuration.redirect_url_for(payment)
      raise MolliePay::ConfigurationError, "No redirect_url provided and default_redirect_path is not configured" if resolved_redirect_url.blank?

      mp = Mollie::Payment.create(
        amount:          mollie_amount(amount),
        description:     description,
        redirectUrl:     resolved_redirect_url,
        webhookUrl:      MolliePay.configuration.webhook_url,
        customerId:      customer.mollie_id,
        sequenceType:    sequence_type,
        method:          method,
        metadata:        metadata,
        **extra_params,
        idempotency_key: SecureRandom.uuid
      )

      persist_created_mollie_payment(payment, mp)
    end

    def persist_created_mollie_payment(payment, mp)
      payment.assign_attributes(
        mollie_id:         mp.id,
        status:            mp.status,
        checkout_url:      mp.checkout_url,
        created_at_mollie: mp.try(:created_at)
      )

      saved_payment, result = Payment.save_new_mollie_record(payment)
      if result == :inserted
        saved_payment
      else
        saved_payment.attach_checkout_url!(mp.checkout_url)
      end
    end

    # Mollie stops a subscription itself after failed payments and sends no
    # webhook for it, so a subscription stored as running may already be gone
    # (404) or cancelled (422) there. Both leave it cancelled, as asked.
    def cancel_subscription_on_mollie(subscription)
      Mollie::Customer::Subscription.cancel(subscription.mollie_id, customer_id: mollie_customer.mollie_id)
    rescue Mollie::ResourceNotFoundError
      nil
    rescue Mollie::RequestError => error
      raise unless error.status == 422 && error.detail.to_s.match?(/has been cancell?ed/i)
    end

    # Two calls that both find no customer each create one at Mollie. The call
    # that saves second returns the customer the first one saved and has its
    # own deleted at Mollie by a job, so the owner is left with one customer
    # there even when that delete has to be retried.
    def create_mollie_customer_on_mollie
      mc = Mollie::Customer.create(
        name:            respond_to?(:name)  ? name  : nil,
        email:           respond_to?(:email) ? email : nil,
        idempotency_key: SecureRandom.uuid
      )
      create_mollie_customer!(mollie_id: mc.id)
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      customer = reload_mollie_customer || raise
      DeleteMollieCustomerJob.perform_later(mc.id) unless customer.mollie_id == mc.id
      customer
    end

    def verify_sales_invoice_ownership!(invoice)
      raise MolliePay::Error, "Sales invoice does not belong to this customer" unless mollie_sales_invoices.exists?(id: invoice.id)
    end

    def build_sales_invoice_recipient
      if respond_to?(:organization_name) && organization_name.present?
        { type: "business", organization_name: organization_name }.tap do |r|
          r[:email]      = email      if respond_to?(:email) && email.present?
          r[:vat_number] = vat_number if respond_to?(:vat_number) && vat_number.present?
        end
      else
        {}.tap do |r|
          r[:type]        = "consumer"
          r[:given_name]  = name       if respond_to?(:name) && name.present?
          r[:email]       = email      if respond_to?(:email) && email.present?
        end
      end
    end

    def mollie_amount(amount)
      MolliePay.mollie_amount(amount)
    end
  end
end
