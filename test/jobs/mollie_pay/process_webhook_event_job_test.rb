require "test_helper"

module MolliePay
  class ProcessWebhookEventJobTest < ActiveJob::TestCase
    SALES_INVOICE_EVENT_TYPES = %w[
      sales-invoice.created sales-invoice.issued sales-invoice.canceled sales-invoice.paid
      sales-invoice.e-invoice-failed sales-invoice.e-invoice-issued
    ].freeze

    test "sales-invoice.paid updates the local invoice and enqueues the paid hook" do
      invoice = mollie_pay_sales_invoices(:acme_issued)

      Mollie::SalesInvoice.stub(:get, fake_mollie_sales_invoice_response(id: invoice.mollie_id, status: "paid")) do
        ProcessWebhookEventJob.perform_now(event("sales-invoice.paid", invoice.mollie_id))
      end

      invoice.reload
      assert_equal "paid", invoice.status
      assert_not_nil invoice.paid_at
      assert_enqueued_with job: NotifyBillableJob, args: [ invoice.customer.owner, :on_mollie_sales_invoice_paid, invoice ]
    end

    test "sales-invoice.issued updates a draft and enqueues the issued hook" do
      invoice = mollie_pay_sales_invoices(:acme_draft)

      Mollie::SalesInvoice.stub(:get, fake_mollie_sales_invoice_response(id: invoice.mollie_id, status: "issued")) do
        ProcessWebhookEventJob.perform_now(event("sales-invoice.issued", invoice.mollie_id))
      end

      assert_equal "issued", invoice.reload.status
      assert_equal "INV-0000001", invoice.invoice_number
      assert_enqueued_with job: NotifyBillableJob, args: [ invoice.customer.owner, :on_mollie_sales_invoice_issued, invoice ]
    end

    test "every sales-invoice event type syncs the invoice from Mollie" do
      invoice = mollie_pay_sales_invoices(:acme_draft)

      SALES_INVOICE_EVENT_TYPES.each do |type|
        fetched = []
        get = ->(id) { fetched << id; fake_mollie_sales_invoice_response(id: id, status: "draft") }

        Mollie::SalesInvoice.stub(:get, get) do
          ProcessWebhookEventJob.perform_now(event(type, invoice.mollie_id))
        end

        assert_equal [ invoice.mollie_id ], fetched, "expected #{type} to fetch the invoice"
      end
    end

    test "a repeated sales-invoice.paid event does not enqueue the hook again" do
      invoice = mollie_pay_sales_invoices(:acme_issued)

      Mollie::SalesInvoice.stub(:get, fake_mollie_sales_invoice_response(id: invoice.mollie_id, status: "paid")) do
        ProcessWebhookEventJob.perform_now(event("sales-invoice.paid", invoice.mollie_id))

        assert_no_enqueued_jobs only: NotifyBillableJob do
          ProcessWebhookEventJob.perform_now(event("sales-invoice.paid", invoice.mollie_id))
        end
      end
    end

    test "a sales-invoice event without a local invoice is discarded without calling Mollie" do
      assert_no_difference -> { SalesInvoice.count } do
        Mollie::SalesInvoice.stub(:get, ->(_) { flunk "Mollie should not be called" }) do
          ProcessWebhookEventJob.perform_now(event("sales-invoice.created", "invoice_unknown"))
        end
      end

      assert_no_enqueued_jobs
    end

    test "a sales-invoice event for an invoice Mollie no longer has is discarded" do
      invoice = mollie_pay_sales_invoices(:acme_draft)

      Mollie::SalesInvoice.stub(:get, ->(_) { raise Mollie::ResourceNotFoundError.new({}) }) do
        ProcessWebhookEventJob.perform_now(event("sales-invoice.canceled", invoice.mollie_id))
      end

      assert_equal "draft", invoice.reload.status
      assert_no_enqueued_jobs
    end

    test "a sales-invoice event is retried when Mollie fails" do
      invoice = mollie_pay_sales_invoices(:acme_issued)

      Mollie::SalesInvoice.stub(:get, ->(_) { raise Mollie::RequestError.new({}) }) do
        ProcessWebhookEventJob.perform_now(event("sales-invoice.paid", invoice.mollie_id))
      end

      assert_enqueued_jobs 1, only: ProcessWebhookEventJob
    end

    test "events other than sales invoices are ignored without calling Mollie" do
      [ "payment.paid", "refund.refunded", "payment-link.paid", "future.unknown-type" ].each do |type|
        Mollie::SalesInvoice.stub(:get, ->(_) { flunk "Mollie should not be called for #{type}" }) do
          assert_nothing_raised do
            ProcessWebhookEventJob.perform_now(event(type, "entity_xyz"))
          end
        end
      end

      assert_no_enqueued_jobs
    end

    private

      def event(type, entity_id)
        {
          "resource" => "event",
          "id" => "event_#{SecureRandom.hex(4)}",
          "type" => type,
          "entityId" => entity_id,
          "createdAt" => "2026-03-22T10:00:00+00:00"
        }
      end
  end
end
