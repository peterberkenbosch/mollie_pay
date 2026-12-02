module MolliePay
  class SalesInvoice < ApplicationRecord
    include MolliePay::Syncable

    STATUS_DRAFT    = "draft"
    STATUS_ISSUED   = "issued"
    STATUS_PAID     = "paid"
    STATUS_CANCELED = "cancelled" # Mollie's spelling

    STATUSES = [
      STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", STATUS_PAID,
      "overdue", "payment-reversed", STATUS_CANCELED, "expired", "failed"
    ].freeze

    ISSUED_HOOK_FROM = [ STATUS_DRAFT, "issuing" ].freeze

    ALLOWED_FROM = {
      STATUS_DRAFT       => [].freeze,
      "issuing"          => [ STATUS_DRAFT ].freeze,
      STATUS_ISSUED      => [ STATUS_DRAFT, "issuing", "pending-payment", "overdue", STATUS_PAID, "payment-reversed" ].freeze,
      "pending-payment"  => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "overdue", STATUS_PAID, "payment-reversed" ].freeze,
      "overdue"          => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", STATUS_PAID, "payment-reversed" ].freeze,
      STATUS_PAID        => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", "overdue", "payment-reversed" ].freeze,
      "payment-reversed" => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", "overdue", STATUS_PAID ].freeze,
      STATUS_CANCELED    => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", "overdue", STATUS_PAID, "payment-reversed" ].freeze,
      "expired"          => [ STATUS_DRAFT, "issuing", STATUS_ISSUED, "pending-payment", "overdue", STATUS_PAID, "payment-reversed" ].freeze,
      "failed"           => [ STATUS_DRAFT, "issuing" ].freeze
    }.freeze

    belongs_to :customer

    validates :mollie_id, presence: true, uniqueness: true
    validates :status,    inclusion: { in: STATUSES }
    validates :amount,    numericality: { greater_than: 0 }, allow_nil: true
    validate  :amount_within_precision
    validates :currency,  presence: true, allow_nil: true

    scope :draft,   -> { where(status: STATUS_DRAFT) }
    scope :issued,  -> { where(status: STATUS_ISSUED) }
    scope :paid,    -> { where(status: STATUS_PAID) }
    scope :overdue, -> { where(status: STATUS_ISSUED).where("due_at < ?", Time.current) }

    def self.record_from_mollie(mollie_si, customer, expected_version: UNTRACKED)
      invoice = find_or_initialize_by(mollie_id: mollie_si.id)
      amount   = mollie_si.total_amount ? mollie_value_to_decimal(mollie_si.total_amount) : nil
      currency = mollie_si.total_amount&.currency

      if invoice.new_record?
        guard_mid_flight_deletion!(expected_version)

        invoice.assign_attributes(
          customer:             customer,
          status:               mollie_si.status,
          invoice_number:       mollie_si.invoice_number,
          amount:               amount,
          currency:             currency,
          recipient_identifier: mollie_si.recipient_identifier,
          memo:                 mollie_si.memo,
          issued_at:            mollie_si.issued_at,
          paid_at:              mollie_si.paid_at,
          due_at:               mollie_si.due_at
        )

        invoice, insert_result = save_new_mollie_record(invoice)

        if insert_result == :inserted
          notify_billable(invoice, customer)
          invoice
        else
          sync_existing_invoice(
            invoice,
            mollie_si,
            customer,
            amount:           amount,
            currency:         currency,
            expected_version: expected_version
          )
        end
      else
        sync_existing_invoice(
          invoice,
          mollie_si,
          customer,
          amount:           amount,
          currency:         currency,
          expected_version: expected_version
        )
      end
    end

    def mollie_record
      Mollie::SalesInvoice.get(mollie_id)
    end

    def mark_paid!
      now = Time.current
      conditional_sync_update!(
        from_status:         STATUS_ISSUED,
        attributes:          { status: STATUS_PAID },
        coalesce_attributes: { paid_at: now },
        now:                 now
      )
    end

    def draft?
      status == STATUS_DRAFT
    end

    def issued?
      status == STATUS_ISSUED
    end

    def paid?
      status == STATUS_PAID
    end

    def canceled?
      status == STATUS_CANCELED
    end

    # Nil for an invoice that has no amount yet, such as a draft.
    def mollie_amount
      return if amount.nil? || currency.nil?

      MolliePay.mollie_amount(amount, currency: currency)
    end

    private_class_method def self.sync_existing_invoice(invoice, mollie_si, customer, amount:, currency:, expected_version:)
      attrs = {
        customer_id:          customer.id,
        invoice_number:       mollie_si.invoice_number,
        amount:               amount,
        currency:             currency,
        recipient_identifier: mollie_si.recipient_identifier,
        memo:                 mollie_si.memo,
        due_at:               mollie_si.due_at
      }

      invoice.assign_attributes(attrs.merge(customer: customer, status: mollie_si.status))
      invoice.validate!

      coalesce_attributes = {
        issued_at: mollie_si.issued_at,
        paid_at:   mollie_si.paid_at
      }

      outcome = sync_existing_record(
        invoice,
        target_status:       mollie_si.status,
        attributes:          attrs,
        coalesce_attributes: coalesce_attributes,
        expected_version:    expected_version,
        transition_groups:   transition_groups_for(mollie_si.status)
      )

      notify_billable(invoice, customer) if outcome == :transitioned
      invoice
    end

    private_class_method def self.transition_groups_for(status)
      if status == STATUS_ISSUED
        [
          { from: ISSUED_HOOK_FROM, outcome: :transitioned },
          { from: ALLOWED_FROM.fetch(STATUS_ISSUED) - ISSUED_HOOK_FROM, outcome: :transitioned_silently }
        ]
      end
    end

    private_class_method def self.notify_billable(invoice, customer)
      billable = customer.owner

      if invoice.issued?
        NotifyBillableJob.perform_later(billable, :on_mollie_sales_invoice_issued, invoice)
      elsif invoice.paid?
        NotifyBillableJob.perform_later(billable, :on_mollie_sales_invoice_paid, invoice)
      end
    end
  end
end
