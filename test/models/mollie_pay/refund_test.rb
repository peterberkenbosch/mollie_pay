require "test_helper"

module MolliePay
  class RefundTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "refunded? reflects status" do
      refund = mollie_pay_refunds(:acme_refund)
      assert_not refund.refunded?

      refund.status = "refunded"
      assert refund.refunded?
    end

    test "canceled? reflects status" do
      refund = mollie_pay_refunds(:acme_refund)
      assert_not refund.canceled?

      refund.status = "canceled"
      assert refund.canceled?
    end

    test "canceled scope returns canceled refunds" do
      refund = mollie_pay_refunds(:acme_refund)
      assert_not_includes Refund.canceled, refund

      refund.update!(status: "canceled")
      assert_includes Refund.canceled, refund
    end

    test "CANCELABLE_STATUSES includes queued and pending only" do
      assert_equal %w[ queued pending ], Refund::CANCELABLE_STATUSES
    end

    test "RefundNotCancelable inherits from MolliePay::Error" do
      assert_operator MolliePay::RefundNotCancelable, :<, MolliePay::Error
    end

    test "mark_canceled! transitions queued, pending, and processing refunds to canceled and returns self" do
      refund = mollie_pay_refunds(:acme_refund)

      %w[ queued pending processing ].each do |initial_status|
        refund.update_columns(status: initial_status, refunded_at: nil)

        result = refund.mark_canceled!

        assert_same refund, result
        assert_equal "canceled", refund.status
        assert_equal "canceled", refund.reload.status
      end
    end

    test "mark_canceled! leaves refunded and failed refunds untouched" do
      refund = mollie_pay_refunds(:acme_refund)
      original_refunded_at = 1.day.ago.change(usec: 0)
      refund.update_columns(status: "refunded", refunded_at: original_refunded_at)

      result = refund.mark_canceled!

      assert_same refund, result
      assert_equal "refunded", refund.status
      assert_equal original_refunded_at, refund.refunded_at
      assert_equal "refunded", refund.reload.status

      refund.update_columns(status: "failed", refunded_at: nil)

      result = refund.mark_canceled!

      assert_same refund, result
      assert_equal "failed", refund.status
      assert_equal "failed", refund.reload.status
    end

    test "requires valid status" do
      refund = mollie_pay_refunds(:acme_refund)
      refund.status = "nonsense"
      assert_not refund.valid?
    end

    test "accepts every status Mollie returns" do
      refund = mollie_pay_refunds(:acme_refund)

      %w[ queued pending processing refunded failed canceled ].each do |status|
        refund.status = status
        assert refund.valid?, "expected #{status} to be a valid refund status"
      end
    end

    test "record_from_mollie stores a canceled refund without firing the refund hook" do
      existing = mollie_pay_refunds(:acme_refund)

      mollie_refund = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "canceled",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Refund.record_from_mollie(mollie_refund)

      assert_equal "canceled", existing.reload.status
      assert_nil existing.refunded_at
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "requires positive amount" do
      refund = mollie_pay_refunds(:acme_refund)
      refund.amount = 0
      assert_not refund.valid?
    end

    test "refunded scope returns refunded refunds" do
      refund = mollie_pay_refunds(:acme_refund)
      assert_not_includes Refund.refunded, refund

      refund.update!(status: "refunded", refunded_at: Time.current)
      assert_includes Refund.refunded, refund
    end

    test "record_from_mollie creates refund from mollie object" do
      payment = mollie_pay_payments(:acme_oneoff)

      mollie_refund = stub_mollie_refund(
        id:              "re_new789",
        status:          "pending",
        payment_id:      payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      refund = Refund.record_from_mollie(mollie_refund)

      assert_equal "re_new789", refund.mollie_id
      assert_equal "pending", refund.status
      assert_equal BigDecimal("75.00"), refund.amount
    end

    test "record_from_mollie updates existing refund" do
      existing = mollie_pay_refunds(:acme_refund)

      mollie_refund = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "refunded",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Refund.record_from_mollie(mollie_refund)

      assert_equal "refunded", existing.reload.status
      assert_not_nil existing.refunded_at
    end

    test "record_from_mollie calls refund hook on status transition" do
      existing = mollie_pay_refunds(:acme_refund)

      mollie_refund = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "refunded",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Refund.record_from_mollie(mollie_refund)

      assert_equal "refunded", existing.reload.status
      assert_not_nil existing.refunded_at
      assert_enqueued_with job: NotifyBillableJob, args: [ existing.payment.customer.owner, :on_mollie_refund_processed, existing ]
    end

    test "record_from_mollie does not overwrite refunded_at on duplicate webhook" do
      existing = mollie_pay_refunds(:acme_refund)
      existing.update!(status: "refunded", refunded_at: 1.day.ago)
      original_refunded_at = existing.refunded_at

      mollie_refund = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "refunded",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Refund.record_from_mollie(mollie_refund)

      assert_equal original_refunded_at, existing.reload.refunded_at
    end

    test "mollie_record fetches the refund through its payment" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_id = refund.payment.mollie_id
      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment_id}/refunds/#{refund.mollie_id}")
        .to_return(status: 200, body: mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_id),
                   headers: { "Content-Type" => "application/hal+json" })

      assert_equal refund.mollie_id, refund.mollie_record.id
    end

    test "ALLOWED_FROM covers every status without self-edges or terminal egress" do
      assert_equal Refund::STATUSES.sort, Refund::ALLOWED_FROM.keys.sort

      Refund::ALLOWED_FROM.each do |status, predecessors|
        assert_not_includes predecessors, status
        assert_empty predecessors - Refund::STATUSES
      end

      all_predecessors = Refund::ALLOWED_FROM.values.flatten
      assert_not_includes all_predecessors, "refunded"
      assert_not_includes all_predecessors, "failed"
      assert_not_includes all_predecessors, "canceled"
    end

    test "record_from_mollie ignores stale statuses landing on refunded, failed, or canceled" do
      existing = mollie_pay_refunds(:acme_refund)

      %w[ refunded failed canceled ].each do |terminal_status|
        original_refunded_at = terminal_status == "refunded" ? 1.day.ago.change(usec: 0) : nil
        existing.update_columns(
          status:      terminal_status,
          amount:      BigDecimal("75.00"),
          refunded_at: original_refunded_at
        )

        %w[ queued pending processing ].each do |stale_status|
          stale = stub_mollie_refund(
            id:              existing.mollie_id,
            status:          stale_status,
            payment_id:      existing.payment.mollie_id,
            amount_value:    "99.00",
            amount_currency: "EUR"
          )

          result = Refund.record_from_mollie(stale)

          assert_equal terminal_status, result.status
          assert_equal BigDecimal("75.00"), result.amount
          assert_not result.changed?
          assert_equal terminal_status, existing.reload.status
          assert_equal BigDecimal("75.00"), existing.amount
          if original_refunded_at
            assert_equal original_refunded_at, existing.refunded_at
          else
            assert_nil existing.refunded_at
          end
          assert_no_enqueued_jobs only: NotifyBillableJob
        end
      end

      existing.update_columns(status: "processing", amount: BigDecimal("75.00"), refunded_at: nil)
      %w[ queued pending ].each do |stale_status|
        stale = stub_mollie_refund(
          id: existing.mollie_id, status: stale_status, payment_id: existing.payment.mollie_id,
          amount_value: "99.00", amount_currency: "EUR"
        )
        Refund.record_from_mollie(stale)
        assert_equal "processing", existing.reload.status
        assert_equal BigDecimal("75.00"), existing.amount
      end
    end

    test "record_from_mollie fires refund processed hook once when two concurrent writers see processing" do
      existing = mollie_pay_refunds(:acme_refund)
      existing.update!(status: "processing")
      stale = Refund.find(existing.id)
      refunded = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "refunded",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )
      processed_ids = []
      Organization.define_method(:on_mollie_refund_processed) { |refund| processed_ids << refund.mollie_id }

      perform_enqueued_jobs(only: NotifyBillableJob) do
        Refund.record_from_mollie(refunded)
        original_refunded_at = existing.reload.refunded_at

        Refund.stub(:find_or_initialize_by, stale) do
          Refund.record_from_mollie(refunded)
        end

        assert_equal original_refunded_at, existing.reload.refunded_at
      end

      assert_equal [ existing.mollie_id ], processed_ids
      assert_equal "refunded", existing.reload.status
    ensure
      Organization.remove_method(:on_mollie_refund_processed)
    end

    test "record_from_mollie recovers from mollie_id uniqueness RecordInvalid on concurrent insert" do
      payment = mollie_pay_payments(:acme_oneoff)
      winner = Refund.create!(
        payment: payment, mollie_id: "re_insert_invalid", status: "pending",
        amount: BigDecimal("75.00"), currency: "EUR"
      )

      refunded = stub_mollie_refund(
        id:              "re_insert_invalid",
        status:          "refunded",
        payment_id:      payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      result = Refund.stub(:find_or_initialize_by, Refund.new(mollie_id: "re_insert_invalid")) do
        Refund.record_from_mollie(refunded)
      end

      assert_equal winner.id, result.id
      assert_equal "refunded", winner.reload.status
      assert_not_nil winner.refunded_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_refund_processed, winner ]
    end

    test "record_from_mollie recovers from database RecordNotUnique on concurrent insert" do
      payment = mollie_pay_payments(:acme_oneoff)
      winner = Refund.create!(
        payment: payment, mollie_id: "re_insert_unique", status: "pending",
        amount: BigDecimal("75.00"), currency: "EUR"
      )
      new_refund = Refund.new(mollie_id: "re_insert_unique")
      new_refund.define_singleton_method(:valid?) { |*| true }

      refunded = stub_mollie_refund(
        id:              "re_insert_unique",
        status:          "refunded",
        payment_id:      payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      result = Refund.stub(:find_or_initialize_by, new_refund) do
        Refund.record_from_mollie(refunded)
      end

      assert_equal winner.id, result.id
      assert_equal "refunded", winner.reload.status
      assert_not_nil winner.refunded_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_refund_processed, winner ]
    end

    test "record_from_mollie raises RecordInvalid for invalid status or amount on existing refund" do
      existing = mollie_pay_refunds(:acme_refund)

      invalid_status = stub_mollie_refund(
        id: existing.mollie_id, status: "nonsense", payment_id: existing.payment.mollie_id,
        amount_value: "75.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Refund.record_from_mollie(invalid_status) }

      zero_amount = stub_mollie_refund(
        id: existing.mollie_id, status: "processing", payment_id: existing.payment.mollie_id,
        amount_value: "0.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Refund.record_from_mollie(zero_amount) }

      too_precise = stub_mollie_refund(
        id: existing.mollie_id, status: "processing", payment_id: existing.payment.mollie_id,
        amount_value: "10.12345", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Refund.record_from_mollie(too_precise) }

      assert_equal "queued", existing.reload.status
      assert_equal BigDecimal("75.00"), existing.amount
    end

    test "record_from_mollie enqueues refund processed hook when inserting a brand-new refunded refund" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_refund = stub_mollie_refund(
        id:              "re_new_refunded",
        status:          "refunded",
        payment_id:      payment.mollie_id,
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      refund = Refund.record_from_mollie(mollie_refund)

      assert_equal "refunded", refund.status
      assert_not_nil refund.refunded_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_refund_processed, refund ]
    end

    test "record_from_mollie does not enqueue refunded hook when processing transition reloads after concurrent refund" do
      existing = mollie_pay_refunds(:acme_refund)

      existing.define_singleton_method(:reload) do |*args|
        Refund.where(id: id).update_all(status: "refunded", refunded_at: Time.current)
        super(*args)
      end

      processing_mr = stub_mollie_refund(
        id:              existing.mollie_id,
        status:          "processing",
        payment_id:      existing.payment.mollie_id,
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Refund.stub(:find_or_initialize_by, existing) do
        Refund.record_from_mollie(processing_mr)
      end

      assert_equal "refunded", existing.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    private

      def stub_mollie_refund(id:, status:, payment_id:, amount_value:, amount_currency:)
        amount = OpenStruct.new(value: amount_value, currency: amount_currency)
        OpenStruct.new(
          id:         id,
          status:     status,
          payment_id: payment_id,
          amount:     amount
        )
      end
  end
end
