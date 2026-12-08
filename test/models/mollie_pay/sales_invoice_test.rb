require "test_helper"

module MolliePay
  class SalesInvoiceTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    # The sales-invoice-status-response enum in Mollie's OpenAPI spec.
    MOLLIE_STATUSES = %w[ draft issuing issued pending-payment paid overdue payment-reversed cancelled expired failed ].freeze

    test "record_from_mollie creates new record" do
      customer = mollie_pay_customers(:acme)
      mollie_si = fake_mollie_si(
        id: "invoice_new123",
        status: "issued",
        invoice_number: "INV-0000001",
        recipient_identifier: "cust-xyz",
        memo: "Thank you",
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: Time.current,
        paid_at: nil,
        due_at: 30.days.from_now
      )

      invoice = SalesInvoice.record_from_mollie(mollie_si, customer)

      assert_equal "invoice_new123", invoice.mollie_id
      assert_equal "issued", invoice.status
      assert_equal "INV-0000001", invoice.invoice_number
      assert_equal BigDecimal("107.69"), invoice.amount
      assert_equal "EUR", invoice.currency
      assert_equal "cust-xyz", invoice.recipient_identifier
      assert_equal "Thank you", invoice.memo
    end

    test "record_from_mollie updates existing record on status change" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: "INV-0000002",
        recipient_identifier: "cust-abc",
        memo: "Updated",
        amount_value: BigDecimal("50.00"),
        amount_currency: "EUR",
        issued_at: Time.current,
        paid_at: nil,
        due_at: 30.days.from_now
      )

      SalesInvoice.record_from_mollie(mollie_si, customer)

      existing.reload
      assert_equal "issued", existing.status
      assert_equal "INV-0000002", existing.invoice_number
      assert_equal BigDecimal("50.00"), existing.amount
    end

    test "record_from_mollie fires on_mollie_sales_invoice_paid on transition" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "paid",
        invoice_number: existing.invoice_number,
        recipient_identifier: existing.recipient_identifier,
        memo: existing.memo,
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: existing.issued_at,
        paid_at: Time.current,
        due_at: existing.due_at
      )

      SalesInvoice.record_from_mollie(mollie_si, customer)

      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, existing ]
    end

    test "record_from_mollie fires on_mollie_sales_invoice_issued on transition" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: "INV-0000003",
        recipient_identifier: "cust-xyz",
        memo: "Issued now",
        amount_value: BigDecimal("50.00"),
        amount_currency: "EUR",
        issued_at: Time.current,
        paid_at: nil,
        due_at: 30.days.from_now
      )

      SalesInvoice.record_from_mollie(mollie_si, customer)

      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_issued, existing ]
    end

    test "record_from_mollie does NOT fire hooks when status unchanged" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: existing.invoice_number,
        recipient_identifier: existing.recipient_identifier,
        memo: "Updated memo",
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: existing.issued_at,
        paid_at: nil,
        due_at: existing.due_at
      )

      SalesInvoice.record_from_mollie(mollie_si, customer)

      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie keeps issued_at and paid_at once set" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)
      stale_version = existing.sync_version
      paid_at = 1.hour.ago.change(usec: 0)
      existing.update!(status: "paid", paid_at: paid_at, sync_version: stale_version + 1)

      # A response fetched before the invoice was paid, saved after.
      stale = fake_mollie_si(id: existing.mollie_id, status: "issued", issued_at: nil, paid_at: nil)

      assert_raises(MolliePay::StaleSyncError) do
        SalesInvoice.record_from_mollie(stale, customer, expected_version: stale_version)
      end

      existing.reload
      assert_equal "paid", existing.status
      assert_equal Time.zone.parse("2026-03-01 12:00:00"), existing.issued_at
      assert_equal paid_at, existing.paid_at
      assert_no_enqueued_jobs only: NotifyBillableJob

      SalesInvoice.record_from_mollie(stale, customer)

      existing.reload
      assert_equal "issued", existing.status
      assert_equal Time.zone.parse("2026-03-01 12:00:00"), existing.issued_at
      assert_equal paid_at, existing.paid_at
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie recovers from mollie_id taken RecordInvalid on concurrent insert" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)
      duplicate = SalesInvoice.new(mollie_id: existing.mollie_id)

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "paid",
        invoice_number: "INV-RACE-1",
        amount_value: BigDecimal("50.00"),
        amount_currency: "EUR",
        paid_at: Time.current
      )

      result = SalesInvoice.stub(:find_or_initialize_by, duplicate) do
        SalesInvoice.record_from_mollie(mollie_si, customer)
      end

      assert_equal existing.id, result.id
      assert_equal "paid", result.status
      assert_equal "paid", existing.reload.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, existing ]
    end

    test "record_from_mollie recovers from database RecordNotUnique on concurrent insert" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)
      reached_before_create = false

      duplicate = SalesInvoice.new(mollie_id: existing.mollie_id)
      duplicate.define_singleton_method(:valid?) { |_context = nil| true }
      duplicate.define_singleton_method(:set_uuid) do
        reached_before_create = true
        super()
      end

      mollie_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "paid",
        invoice_number: "INV-RACE-2",
        amount_value: BigDecimal("75.00"),
        amount_currency: "EUR",
        paid_at: Time.current
      )

      result = SalesInvoice.stub(:find_or_initialize_by, duplicate) do
        SalesInvoice.record_from_mollie(mollie_si, customer)
      end

      assert reached_before_create, "expected insert to pass validation and hit database unique constraint"
      assert_equal existing.id, result.id
      assert_equal "paid", result.status
      assert_equal "paid", existing.reload.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, existing ]
    end

    test "draft scope returns draft invoices" do
      draft = mollie_pay_sales_invoices(:acme_draft)
      issued = mollie_pay_sales_invoices(:acme_issued)

      assert_includes SalesInvoice.draft, draft
      assert_not_includes SalesInvoice.draft, issued
    end

    test "issued scope returns issued invoices" do
      issued = mollie_pay_sales_invoices(:acme_issued)
      draft = mollie_pay_sales_invoices(:acme_draft)

      assert_includes SalesInvoice.issued, issued
      assert_not_includes SalesInvoice.issued, draft
    end

    test "paid scope returns paid invoices" do
      assert_empty SalesInvoice.paid
    end

    test "overdue scope returns issued invoices past due" do
      issued = mollie_pay_sales_invoices(:acme_issued)
      issued.update!(due_at: 1.day.ago)

      assert_includes SalesInvoice.overdue, issued
    end

    test "overdue scope excludes invoices not yet due" do
      issued = mollie_pay_sales_invoices(:acme_issued)
      issued.update!(due_at: 1.day.from_now)

      assert_not_includes SalesInvoice.overdue, issued
    end

    test "requires mollie_id" do
      invoice = SalesInvoice.new(status: "draft")
      assert_not invoice.valid?
      assert_includes invoice.errors[:mollie_id], "can't be blank"
    end

    test "requires unique mollie_id" do
      existing = mollie_pay_sales_invoices(:acme_draft)
      invoice = SalesInvoice.new(
        mollie_id: existing.mollie_id,
        status: "draft",
        customer: existing.customer
      )
      assert_not invoice.valid?
      assert_includes invoice.errors[:mollie_id], "has already been taken"
    end

    test "requires valid status" do
      invoice = mollie_pay_sales_invoices(:acme_draft)
      invoice.status = "nonsense"
      assert_not invoice.valid?
    end

    test "record_from_mollie stores every status Mollie returns" do
      customer = mollie_pay_customers(:acme)

      MOLLIE_STATUSES.each do |status|
        invoice = SalesInvoice.record_from_mollie(fake_mollie_si(id: "invoice_#{status.tr("-", "_")}", status: status), customer)

        assert invoice.persisted?, "expected a #{status} invoice to be stored"
        assert_equal status, invoice.status
      end
    end

    test "statuses match Mollie's sales invoice statuses" do
      assert_equal MOLLIE_STATUSES, SalesInvoice::STATUSES
    end

    test "rejects the canceled spelling Mollie does not use" do
      invoice = mollie_pay_sales_invoices(:acme_draft)
      invoice.status = "canceled"
      assert_not invoice.valid?
    end

    test "requires positive amount when present" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      invoice.amount = 0
      assert_not invoice.valid?

      invoice.amount = -1
      assert_not invoice.valid?
    end

    test "allows nil amount for drafts" do
      invoice = mollie_pay_sales_invoices(:acme_draft)
      invoice.amount = nil
      invoice.currency = nil
      assert invoice.valid?
    end

    test "status predicates" do
      draft = mollie_pay_sales_invoices(:acme_draft)
      assert draft.draft?
      assert_not draft.issued?
      assert_not draft.paid?
      assert_not draft.canceled?

      issued = mollie_pay_sales_invoices(:acme_issued)
      assert issued.issued?
      assert_not issued.draft?

      draft.status = "cancelled"
      assert draft.canceled?
    end

    test "mollie_amount returns formatted hash" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      expected = { currency: "EUR", value: "107.69" }
      assert_equal expected, invoice.mollie_amount
    end

    test "mollie_amount is nil for an invoice with a currency but no amount" do
      invoice = mollie_pay_sales_invoices(:acme_draft)
      invoice.amount = nil
      invoice.currency = "EUR"

      assert_nil invoice.mollie_amount
    end

    test "mollie_amount is nil for an invoice with an amount but no currency" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      invoice.currency = nil

      assert_nil invoice.mollie_amount
    end

    test "ALLOWED_FROM keys match STATUSES with no self-edges and terminal zero egress" do
      assert_equal SalesInvoice::STATUSES.sort, SalesInvoice::ALLOWED_FROM.keys.sort

      SalesInvoice::ALLOWED_FROM.each do |target, allowed_sources|
        assert_not_includes allowed_sources, target, "expected no self-edge for #{target}"
        %w[ cancelled expired failed ].each do |terminal|
          assert_not_includes allowed_sources, terminal, "expected terminal status #{terminal} not to transition to #{target}"
        end
      end
    end

    test "record_from_mollie supports full lifecycle including reversal and re-payment" do
      customer = mollie_pay_customers(:acme)
      invoice = mollie_pay_sales_invoices(:acme_draft)

      assert_no_enqueued_jobs only: NotifyBillableJob do
        SalesInvoice.record_from_mollie(fake_mollie_si(id: invoice.mollie_id, status: "issuing"), customer)
      end
      assert_equal "issuing", invoice.reload.status

      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_issued, invoice ] do
        SalesInvoice.record_from_mollie(
          fake_mollie_si(id: invoice.mollie_id, status: "issued", invoice_number: "INV-LIFE-1", issued_at: Time.current),
          customer
        )
      end
      assert_equal "issued", invoice.reload.status

      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, invoice ] do
        SalesInvoice.record_from_mollie(
          fake_mollie_si(id: invoice.mollie_id, status: "paid", invoice_number: "INV-LIFE-1", paid_at: Time.current),
          customer
        )
      end
      assert_equal "paid", invoice.reload.status

      assert_no_enqueued_jobs only: NotifyBillableJob do
        SalesInvoice.record_from_mollie(
          fake_mollie_si(id: invoice.mollie_id, status: "payment-reversed", invoice_number: "INV-LIFE-1"),
          customer
        )
      end
      assert_equal "payment-reversed", invoice.reload.status

      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, invoice ] do
        SalesInvoice.record_from_mollie(
          fake_mollie_si(id: invoice.mollie_id, status: "paid", invoice_number: "INV-LIFE-1", paid_at: Time.current),
          customer
        )
      end
      assert_equal "paid", invoice.reload.status
    end

    test "record_from_mollie supports skipped post-reversal transitions from paid without firing hooks" do
      customer = mollie_pay_customers(:acme)

      %w[ overdue pending-payment issued ].each do |target|
        invoice = SalesInvoice.create!(
          customer: customer,
          mollie_id: "invoice_paid_to_#{target.tr("-", "_")}",
          status: "paid",
          invoice_number: "INV-SKIP-#{target}",
          paid_at: 1.hour.ago.change(usec: 0)
        )

        assert_no_enqueued_jobs only: NotifyBillableJob do
          SalesInvoice.record_from_mollie(fake_mollie_si(id: invoice.mollie_id, status: target), customer)
        end

        assert_equal target, invoice.reload.status
      end
    end

    test "record_from_mollie supports terminal transitions without firing hooks" do
      customer = mollie_pay_customers(:acme)

      [
        [ "paid", "cancelled" ],
        [ "paid", "expired" ],
        [ "issuing", "failed" ]
      ].each do |initial_status, terminal_status|
        invoice = SalesInvoice.create!(
          customer: customer,
          mollie_id: "invoice_#{initial_status}_to_#{terminal_status}",
          status: initial_status
        )

        assert_no_enqueued_jobs only: NotifyBillableJob do
          SalesInvoice.record_from_mollie(fake_mollie_si(id: invoice.mollie_id, status: terminal_status), customer)
        end

        assert_equal terminal_status, invoice.reload.status
      end
    end

    test "record_from_mollie raises StaleSyncError when stale cycle status lands on paid with old expected_version" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)
      stale_version = existing.sync_version
      paid_at = 1.hour.ago.change(usec: 0)
      existing.update!(status: "paid", paid_at: paid_at, sync_version: stale_version + 1)

      %w[ issued pending-payment overdue ].each do |stale_status|
        stale = fake_mollie_si(
          id: existing.mollie_id,
          status: stale_status,
          invoice_number: "INV-STALE",
          issued_at: nil,
          paid_at: nil
        )

        assert_no_enqueued_jobs only: NotifyBillableJob do
          assert_raises(MolliePay::StaleSyncError) do
            SalesInvoice.record_from_mollie(stale, customer, expected_version: stale_version)
          end
        end

        existing.reload
        assert_equal "paid", existing.status
        assert_equal "INV-0000001", existing.invoice_number
        assert_equal Time.zone.parse("2026-03-01 12:00:00"), existing.issued_at
        assert_equal paid_at, existing.paid_at
      end
    end

    test "record_from_mollie ignores stale draft and issuing over paid without raising StaleSyncError" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)
      stale_version = existing.sync_version
      paid_at = 1.hour.ago.change(usec: 0)
      existing.update!(status: "paid", paid_at: paid_at, sync_version: stale_version + 1)

      %w[ draft issuing ].each do |stale_status|
        stale = fake_mollie_si(
          id: existing.mollie_id,
          status: stale_status,
          invoice_number: "INV-OLD",
          issued_at: nil,
          paid_at: nil
        )

        [ SalesInvoice::UNTRACKED, stale_version ].each do |version|
          result = nil
          assert_no_enqueued_jobs only: NotifyBillableJob do
            result = SalesInvoice.record_from_mollie(stale, customer, expected_version: version)
          end

          assert_equal "paid", result.status
          assert_not result.changed?
          assert_equal "INV-0000001", result.invoice_number
          assert_equal Time.zone.parse("2026-03-01 12:00:00"), result.issued_at
          assert_equal paid_at, result.paid_at
        end
      end
    end

    test "record_from_mollie ignores any stale status landing on terminal invoices" do
      customer = mollie_pay_customers(:acme)

      %w[ cancelled expired failed ].each do |terminal_status|
        invoice = SalesInvoice.create!(
          customer: customer,
          mollie_id: "invoice_terminal_#{terminal_status}",
          status: terminal_status,
          invoice_number: "INV-TERM-#{terminal_status}",
          sync_version: 2
        )

        %w[ draft issuing issued pending-payment overdue paid payment-reversed ].each do |incoming_status|
          stale = fake_mollie_si(id: invoice.mollie_id, status: incoming_status, invoice_number: "INV-OVERWRITE")

          [ SalesInvoice::UNTRACKED, 0 ].each do |version|
            result = nil
            assert_no_enqueued_jobs only: NotifyBillableJob do
              result = SalesInvoice.record_from_mollie(stale, customer, expected_version: version)
            end

            assert_equal terminal_status, result.status
            assert_not result.changed?
            assert_equal "INV-TERM-#{terminal_status}", result.invoice_number
          end
        end
      end
    end

    test "record_from_mollie updates issued from cycle statuses without re-firing issued hook" do
      customer = mollie_pay_customers(:acme)

      %w[ pending-payment overdue paid payment-reversed ].each do |source_status|
        invoice = SalesInvoice.create!(
          customer: customer,
          mollie_id: "invoice_#{source_status.tr("-", "_")}_to_issued",
          status: source_status,
          issued_at: 2.days.ago.change(usec: 0)
        )

        assert_no_enqueued_jobs only: NotifyBillableJob do
          SalesInvoice.record_from_mollie(fake_mollie_si(id: invoice.mollie_id, status: "issued"), customer)
        end

        assert_equal "issued", invoice.reload.status
      end
    end

    test "record_from_mollie raises StaleSyncError when stale paid lands on payment-reversed with old expected_version" do
      customer = mollie_pay_customers(:acme)
      invoice = SalesInvoice.create!(
        customer: customer,
        mollie_id: "invoice_reversed_cas",
        status: "payment-reversed",
        invoice_number: "INV-REV-1",
        paid_at: 2.hours.ago.change(usec: 0),
        sync_version: 3
      )

      stale_paid = fake_mollie_si(id: invoice.mollie_id, status: "paid", invoice_number: "INV-REV-1")

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_raises(MolliePay::StaleSyncError) do
          SalesInvoice.record_from_mollie(stale_paid, customer, expected_version: 2)
        end
      end

      assert_equal "payment-reversed", invoice.reload.status
    end

    test "record_from_mollie casts ISO8601 due_at strings for overdue scope" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)

      travel_to Time.utc(2026, 1, 1, 13, 0, 0) do
        SalesInvoice.record_from_mollie(
          fake_mollie_si(
            id: existing.mollie_id,
            status: "issued",
            invoice_number: "INV-PAST-DUE",
            issued_at: "2025-12-01T12:00:00+00:00",
            due_at: "2026-01-01T12:00:00+00:00"
          ),
          customer
        )

        assert_includes SalesInvoice.overdue, existing.reload
      end
    end

    test "record_from_mollie fires paid hook once on concurrent issued to paid" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)
      stale_instance = SalesInvoice.find(existing.id)
      paid_payload = fake_mollie_si(
        id: existing.mollie_id,
        status: "paid",
        invoice_number: existing.invoice_number,
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: existing.issued_at,
        paid_at: Time.current,
        due_at: existing.due_at
      )

      SalesInvoice.record_from_mollie(paid_payload, customer)
      SalesInvoice.stub(:find_or_initialize_by, stale_instance) do
        SalesInvoice.record_from_mollie(paid_payload, customer)
      end

      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, existing ]
    end

    test "record_from_mollie returns reloaded row on identical-snapshot expected_version mismatch" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)
      existing.update!(sync_version: 2)

      identical = fake_mollie_si(
        id: existing.mollie_id,
        status: existing.status,
        invoice_number: existing.invoice_number,
        recipient_identifier: existing.recipient_identifier,
        memo: existing.memo,
        amount_value: existing.amount,
        amount_currency: existing.currency,
        issued_at: existing.issued_at,
        paid_at: existing.paid_at,
        due_at: existing.due_at
      )

      result = nil
      assert_no_enqueued_jobs only: NotifyBillableJob do
        result = SalesInvoice.record_from_mollie(identical, customer, expected_version: 1)
      end

      assert_equal existing.id, result.id
      assert_equal 2, result.sync_version
      assert_not result.changed?
    end

    test "record_from_mollie raises RecordNotFound when expected_version is an Integer for a deleted invoice" do
      customer = mollie_pay_customers(:acme)
      mollie_si = fake_mollie_si(id: "invoice_deleted_mid_flight", status: "paid")

      assert_no_difference -> { SalesInvoice.count } do
        assert_raises(ActiveRecord::RecordNotFound) do
          SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: 1)
        end
      end
    end

    test "record_from_mollie raises StaleSyncError when expected_version is nil and row already exists with differing state" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)
      mollie_si = fake_mollie_si(id: existing.mollie_id, status: "paid", invoice_number: "INV-NIL-VER")

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_raises(MolliePay::StaleSyncError) do
          SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: nil)
        end
      end

      assert_equal "draft", existing.reload.status
    end

    test "record_from_mollie validates status and amount on existing rows" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_issued)

      [
        fake_mollie_si(id: existing.mollie_id, status: "canceled"),
        fake_mollie_si(id: existing.mollie_id, status: "nonsense"),
        fake_mollie_si(id: existing.mollie_id, status: "issued", amount_value: "0", amount_currency: "EUR"),
        fake_mollie_si(id: existing.mollie_id, status: "issued", amount_value: "-1", amount_currency: "EUR"),
        fake_mollie_si(id: existing.mollie_id, status: "issued", amount_value: "10.12345", amount_currency: "EUR")
      ].each do |invalid_si|
        assert_raises(ActiveRecord::RecordInvalid) do
          SalesInvoice.record_from_mollie(invalid_si, customer)
        end
      end

      existing.reload
      assert_equal "issued", existing.status
      assert_equal BigDecimal("107.69"), existing.amount
    end

    test "mark_paid! transitions an issued invoice once, yields self on win, and returns self" do
      issued = mollie_pay_sales_invoices(:acme_issued)
      initial_version = issued.sync_version
      yielded = []

      returned = issued.mark_paid! { |invoice| yielded << invoice }
      assert_same issued, returned
      assert_equal [ issued ], yielded
      assert_equal "paid", issued.status
      assert_not_nil issued.paid_at
      assert_equal initial_version + 1, issued.sync_version

      original_paid_at = issued.paid_at
      returned = issued.mark_paid! { |invoice| yielded << invoice }
      assert_same issued, returned
      assert_equal [ issued ], yielded
      assert_equal "paid", issued.status
      assert_equal original_paid_at, issued.paid_at
      assert_equal initial_version + 1, issued.sync_version

      issued.update!(status: "payment-reversed")
      version_when_reversed = issued.sync_version

      returned = issued.mark_paid! { |invoice| yielded << invoice }
      assert_same issued, returned
      assert_equal [ issued ], yielded
      assert_equal "payment-reversed", issued.status
      assert_equal original_paid_at, issued.paid_at
      assert_equal version_when_reversed, issued.sync_version
    end

    test "record_from_mollie raises StaleSyncError instead of converging when a version-mismatched sync would fill issued_at" do
      customer = mollie_pay_customers(:acme)
      invoice = mollie_pay_sales_invoices(:acme_issued)
      invoice.update_columns(issued_at: nil, sync_version: 1)

      issued_at = Time.zone.parse("2026-03-16 09:30:00")
      mollie_si = fake_mollie_si(
        id: invoice.mollie_id,
        status: "issued",
        invoice_number: invoice.invoice_number,
        recipient_identifier: invoice.recipient_identifier,
        memo: invoice.memo,
        amount_value: "107.69",
        amount_currency: "EUR",
        issued_at: issued_at,
        due_at: invoice.due_at
      )

      assert_raises(MolliePay::StaleSyncError) do
        SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: 0)
      end
      assert_nil invoice.reload.issued_at

      SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: 1)
      assert_equal issued_at, invoice.reload.issued_at
      assert_equal 2, invoice.sync_version

      # Once issued_at is set, a version-mismatched sync converges without retrying.
      SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: 1)
      assert_equal 2, invoice.reload.sync_version
    end

    test "record_from_mollie dispatches hook for won target_status even if a concurrent paid transition commits before reload" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_sales_invoices(:acme_draft)

      existing.define_singleton_method(:reload) do |*args|
        SalesInvoice.where(id: id).update_all(status: "paid", paid_at: Time.current)
        super(*args)
      end

      issued_si = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: "INV-2026-0099",
        amount_value: "50.00",
        amount_currency: "EUR",
        issued_at: Time.current
      )

      SalesInvoice.stub(:find_or_initialize_by, existing) do
        SalesInvoice.record_from_mollie(issued_si, customer)
      end

      assert_equal "paid", existing.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_issued, existing ]
    end

    test "record_created_from_mollie inserts a new invoice and enqueues its hook once" do
      customer = mollie_pay_customers(:acme)

      issued_si = fake_mollie_si(
        id: "invoice_created_issued",
        status: "issued",
        invoice_number: "INV-2026-1001",
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: Time.current,
        due_at: 30.days.from_now
      )

      issued_invoice = SalesInvoice.record_created_from_mollie(issued_si, customer)
      assert issued_invoice.persisted?
      assert_equal "issued", issued_invoice.status
      assert_equal customer, issued_invoice.customer
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_issued, issued_invoice ]

      clear_enqueued_jobs

      paid_si = fake_mollie_si(
        id: "invoice_created_paid",
        status: "paid",
        invoice_number: "INV-2026-1002",
        amount_value: BigDecimal("50.00"),
        amount_currency: "EUR",
        paid_at: Time.current
      )

      paid_invoice = SalesInvoice.record_created_from_mollie(paid_si, customer)
      assert paid_invoice.persisted?
      assert_equal "paid", paid_invoice.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_sales_invoice_paid, paid_invoice ]
    end

    test "record_created_from_mollie returns existing paid invoice unchanged on replayed issued response" do
      customer = mollie_pay_customers(:acme)
      paid_at = 1.hour.ago.change(usec: 0)
      existing = mollie_pay_sales_invoices(:acme_issued)
      existing.update!(status: "paid", paid_at: paid_at, sync_version: 2)

      replayed_issued = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: "INV-REPLAYED",
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR",
        issued_at: Time.current,
        paid_at: nil
      )

      result = nil
      assert_no_enqueued_jobs only: NotifyBillableJob do
        result = SalesInvoice.record_created_from_mollie(replayed_issued, customer)
      end

      assert_equal existing.id, result.id
      assert_equal "paid", result.status
      assert_equal paid_at, result.paid_at
      assert_equal 2, result.sync_version
      assert_equal "INV-0000001", result.invoice_number
      assert_equal "paid", existing.reload.status
      assert_equal paid_at, existing.paid_at
      assert_equal 2, existing.sync_version
    end

    test "record_created_from_mollie keeps payment-reversed invoice unchanged on replayed paid response" do
      customer = mollie_pay_customers(:acme)
      existing = SalesInvoice.create!(
        customer: customer,
        mollie_id: "invoice_reversed_replay",
        status: "payment-reversed",
        invoice_number: "INV-REV-REPLAY",
        paid_at: 2.hours.ago.change(usec: 0),
        sync_version: 3
      )

      replayed_paid = fake_mollie_si(
        id: existing.mollie_id,
        status: "paid",
        invoice_number: "INV-REV-REPLAY",
        amount_value: BigDecimal("100.00"),
        amount_currency: "EUR",
        paid_at: Time.current
      )

      result = nil
      assert_no_enqueued_jobs only: NotifyBillableJob do
        result = SalesInvoice.record_created_from_mollie(replayed_paid, customer)
      end

      assert_equal existing.id, result.id
      assert_equal "payment-reversed", result.status
      assert_equal 3, result.sync_version
      assert_equal "payment-reversed", existing.reload.status
    end

    test "record_created_from_mollie raises MolliePay::Error when invoice belongs to another customer" do
      existing = mollie_pay_sales_invoices(:acme_issued)
      original_customer_id = existing.customer_id

      other_org = Organization.create!(name: "Other Invoice Org", email: "other-si@org.nl")
      other_customer = Customer.create!(owner: other_org, mollie_id: "cst_other_si")

      replayed = fake_mollie_si(
        id: existing.mollie_id,
        status: "issued",
        invoice_number: existing.invoice_number,
        amount_value: BigDecimal("107.69"),
        amount_currency: "EUR"
      )

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_raises(MolliePay::Error) do
          SalesInvoice.record_created_from_mollie(replayed, other_customer)
        end
      end

      assert_equal original_customer_id, existing.reload.customer_id
    end

    private

    def fake_mollie_si(id:, status:, invoice_number: nil, recipient_identifier: nil,
                       memo: nil, amount_value: nil, amount_currency: nil,
                       issued_at: nil, paid_at: nil, due_at: nil)
      total_amount = if amount_value
        OpenStruct.new(value: amount_value, currency: amount_currency)
      end

      OpenStruct.new(
        id: id,
        status: status,
        invoice_number: invoice_number,
        recipient_identifier: recipient_identifier,
        memo: memo,
        total_amount: total_amount,
        issued_at: issued_at,
        paid_at: paid_at,
        due_at: due_at
      )
    end
  end
end
