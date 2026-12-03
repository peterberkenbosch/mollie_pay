require "test_helper"

module MolliePay
  class PaymentTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "paid? reflects status" do
      assert mollie_pay_payments(:acme_first).paid?
      assert_not mollie_pay_payments(:acme_oneoff).paid?
    end

    test "first_payment? reflects sequence_type" do
      assert mollie_pay_payments(:acme_first).first_payment?
      assert_not mollie_pay_payments(:acme_recurring).first_payment?
    end

    test "recurring? reflects sequence_type" do
      assert mollie_pay_payments(:acme_recurring).recurring?
      assert_not mollie_pay_payments(:acme_first).recurring?
    end

    test "notify_billable enqueues the failed hook for a failed payment" do
      payment = mollie_pay_payments(:acme_oneoff)
      payment.status = "failed"

      payment.notify_billable

      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_payment_failed, payment ]
    end

    test "notify_billable enqueues the charged hook for a paid recurring payment" do
      payment = mollie_pay_payments(:acme_recurring)

      payment.notify_billable

      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_subscription_charged, payment ]
    end

    test "mollie_amount returns correct hash" do
      expected = { currency: "EUR", value: "10.00" }
      assert_equal expected, mollie_pay_payments(:acme_first).mollie_amount
    end

    test "authorized scope returns only authorized payments" do
      authorized = Payment.authorized
      assert_includes authorized, mollie_pay_payments(:acme_authorized)
      assert_not_includes authorized, mollie_pay_payments(:acme_oneoff)
      assert_not_includes authorized, mollie_pay_payments(:acme_first)
    end

    test "paid scope returns only paid payments" do
      paid = Payment.paid
      assert_includes paid, mollie_pay_payments(:acme_first)
      assert_not_includes paid, mollie_pay_payments(:acme_oneoff)
    end

    test "record_from_mollie creates payment from mollie object" do
      customer = mollie_pay_customers(:acme)

      mollie_payment = stub_mollie_payment(
        id:            "tr_new123",
        status:        "open",
        customer_id:   customer.mollie_id,
        sequence_type: "oneoff",
        amount_value:  "25.00",
        amount_currency: "EUR"
      )

      payment = Payment.record_from_mollie(mollie_payment)

      assert_equal "tr_new123", payment.mollie_id
      assert_equal "open", payment.status
      assert_equal BigDecimal("25.00"), payment.amount
    end

    test "record_from_mollie updates existing payment" do
      customer  = mollie_pay_customers(:acme)
      existing  = mollie_pay_payments(:acme_oneoff)

      mollie_payment = stub_mollie_payment(
        id:              existing.mollie_id,
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "oneoff",
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Payment.record_from_mollie(mollie_payment)
      assert_equal "paid", existing.reload.status
    end

    test "record_from_mollie does not overwrite paid_at on duplicate webhook" do
      existing = mollie_pay_payments(:acme_first)
      original_paid_at = existing.paid_at

      mollie_payment = stub_mollie_payment(
        id:              existing.mollie_id,
        status:          "paid",
        customer_id:     existing.customer.mollie_id,
        sequence_type:   "first",
        amount_value:    "10.00",
        amount_currency: "EUR"
      )

      Payment.record_from_mollie(mollie_payment)
      assert_equal original_paid_at, existing.reload.paid_at
    end

    test "record_from_mollie links recurring payment to subscription" do
      customer     = mollie_pay_customers(:acme)
      subscription = mollie_pay_subscriptions(:acme_monthly)

      mollie_payment = stub_mollie_payment(
        id:              "tr_recurring_new",
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "recurring",
        amount_value:    "25.00",
        amount_currency: "EUR",
        subscription_id: subscription.mollie_id
      )

      payment = Payment.record_from_mollie(mollie_payment)
      assert_equal subscription, payment.subscription
    end

    test "record_from_mollie ignores subscription_id when subscription not found locally" do
      customer = mollie_pay_customers(:acme)

      mollie_payment = stub_mollie_payment(
        id:              "tr_orphan",
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "recurring",
        amount_value:    "25.00",
        amount_currency: "EUR",
        subscription_id: "sub_nonexistent"
      )

      payment = Payment.record_from_mollie(mollie_payment)
      assert_nil payment.subscription
    end

    test "record_from_mollie sets authorized_at on first authorized observation" do
      customer = mollie_pay_customers(:acme)

      mollie_payment = stub_mollie_payment(
        id:            "tr_auth1",
        status:        "authorized",
        customer_id:   customer.mollie_id,
        sequence_type: "oneoff",
        amount_value:  "50.00",
        amount_currency: "EUR"
      )

      payment = Payment.record_from_mollie(mollie_payment)
      assert_not_nil payment.authorized_at

      original_authorized_at = payment.authorized_at
      Payment.record_from_mollie(mollie_payment)
      assert_equal original_authorized_at, payment.reload.authorized_at
    end

    test "record_from_mollie populates amount tracking columns" do
      customer = mollie_pay_customers(:acme)

      mollie_payment = stub_mollie_payment(
        id:              "tr_tracked",
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "oneoff",
        amount_value:    "100.00",
        amount_currency: "EUR",
        amount_refunded: OpenStruct.new(value: "10.00", currency: "EUR"),
        amount_remaining: OpenStruct.new(value: "90.00", currency: "EUR"),
        amount_captured: OpenStruct.new(value: "100.00", currency: "EUR"),
        amount_charged_back: OpenStruct.new(value: "5.00", currency: "EUR")
      )

      payment = Payment.record_from_mollie(mollie_payment)

      assert_equal BigDecimal("10.00"), payment.amount_refunded
      assert_equal BigDecimal("90.00"), payment.amount_remaining
      assert_equal BigDecimal("100.00"), payment.amount_captured
      assert_equal BigDecimal("5.00"), payment.amount_charged_back
      assert_enqueued_with job: SyncChargebacksJob, args: [ payment ]
    end

    test "record_from_mollie preserves amount tracking when Mollie omits fields" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)

      mollie_payment = stub_mollie_payment(
        id:              existing.mollie_id,
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "oneoff",
        amount_value:    "75.00",
        amount_currency: "EUR"
      )

      Payment.record_from_mollie(mollie_payment)

      assert_equal 0, existing.reload.amount_refunded
      assert_nil existing.amount_remaining
      assert_equal 0, existing.amount_captured
      assert_equal 0, existing.amount_charged_back
    end

    test "record_from_mollie triggers chargeback sync when amount_charged_back changes" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)
      assert_equal 0, existing.amount_charged_back

      mollie_payment = stub_mollie_payment(
        id:                  existing.mollie_id,
        status:              "paid",
        customer_id:         customer.mollie_id,
        sequence_type:       "first",
        amount_value:        "10.00",
        amount_currency:     "EUR",
        amount_charged_back: OpenStruct.new(value: "5.00", currency: "EUR")
      )

      assert_enqueued_with job: SyncChargebacksJob, args: [ existing ] do
        Payment.record_from_mollie(mollie_payment)
      end

      assert_equal BigDecimal("5.00"), existing.reload.amount_charged_back
    end

    test "record_from_mollie does not trigger chargeback sync when amount_charged_back unchanged" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)

      mollie_payment = stub_mollie_payment(
        id:              existing.mollie_id,
        status:          "paid",
        customer_id:     customer.mollie_id,
        sequence_type:   "first",
        amount_value:    "10.00",
        amount_currency: "EUR"
      )

      assert_no_enqueued_jobs only: SyncChargebacksJob do
        Payment.record_from_mollie(mollie_payment)
      end
    end

    test "record_from_mollie skips notify_billable when status unchanged" do
      existing = mollie_pay_payments(:acme_first)
      assert_equal "paid", existing.status

      mollie_payment = stub_mollie_payment(
        id:              existing.mollie_id,
        status:          "paid",
        customer_id:     existing.customer.mollie_id,
        sequence_type:   "first",
        amount_value:    "10.00",
        amount_currency: "EUR"
      )

      # If notify_billable fires, it would call Mandate.record_from_mollie_payment
      # which calls payment.mollie_record (API call). Since status doesn't change,
      # it should be skipped entirely.
      payment = Payment.record_from_mollie(mollie_payment)
      assert_equal "paid", payment.status
    end

    test "ALLOWED_FROM keys match STATUSES and contain no self-edges" do
      assert_equal Payment::STATUSES.sort, Payment::ALLOWED_FROM.keys.sort

      Payment::ALLOWED_FROM.each do |status, predecessors|
        assert_not_includes predecessors, status, "#{status} must not allow self-transition"
      end
    end

    test "record_from_mollie advances through open, pending, authorized, and paid" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)
      assert_equal "open", existing.status
      assert_equal 0, existing.sync_version

      pending_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "pending", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )
      Payment.record_from_mollie(pending_mp)
      existing.reload
      assert_equal "pending", existing.status
      assert_equal 1, existing.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob

      authorized_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "authorized", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )
      Payment.record_from_mollie(authorized_mp)
      existing.reload
      assert_equal "authorized", existing.status
      assert_not_nil existing.authorized_at
      assert_equal 2, existing.sync_version
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_authorized, existing ]

      original_authorized_at = existing.authorized_at
      clear_enqueued_jobs

      paid_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )
      Payment.record_from_mollie(paid_mp)
      existing.reload
      assert_equal "paid", existing.status
      assert_not_nil existing.paid_at
      assert_equal original_authorized_at, existing.authorized_at
      assert_equal 3, existing.sync_version
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, existing ]
    end

    test "record_from_mollie transitions open directly to paid once" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)
      paid_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )

      Payment.record_from_mollie(paid_mp)
      existing.reload
      assert_equal "paid", existing.status
      assert_not_nil existing.paid_at
      assert_equal 1, existing.sync_version
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, existing ]

      original_paid_at = existing.paid_at
      travel 5.minutes do
        Payment.record_from_mollie(paid_mp)
      end

      assert_equal original_paid_at, existing.reload.paid_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
    end

    test "record_from_mollie transitions authorized to canceled, expired, and failed" do
      customer = mollie_pay_customers(:acme)
      transitions = {
        "canceled" => [ :canceled_at, :on_mollie_payment_canceled ],
        "expired"  => [ :expired_at, :on_mollie_payment_expired ],
        "failed"   => [ :failed_at, :on_mollie_payment_failed ]
      }

      transitions.each do |target_status, (timestamp_col, expected_hook)|
        clear_enqueued_jobs
        authorized_at = 1.hour.ago.change(usec: 0)
        payment = Payment.create!(
          customer: customer, mollie_id: "tr_auth_to_#{target_status}",
          status: "authorized", authorized_at: authorized_at,
          amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff"
        )
        mp = stub_mollie_payment(
          id: payment.mollie_id, status: target_status, customer_id: customer.mollie_id,
          sequence_type: "oneoff", amount_value: "50.00", amount_currency: "EUR"
        )

        Payment.record_from_mollie(mp)
        payment.reload

        assert_equal target_status, payment.status
        assert_not_nil payment.public_send(timestamp_col)
        assert_equal authorized_at, payment.authorized_at
        assert_equal 1, payment.sync_version
        assert_enqueued_jobs 1, only: NotifyBillableJob
        assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, expected_hook, payment ]

        first_timestamp = payment.public_send(timestamp_col)
        travel 5.minutes do
          Payment.record_from_mollie(mp)
        end
        assert_equal first_timestamp, payment.reload.public_send(timestamp_col)
        assert_enqueued_jobs 1, only: NotifyBillableJob
      end
    end

    test "record_from_mollie ignores stale status responses on terminal payments without side effects" do
      customer = mollie_pay_customers(:acme)
      terminal_statuses = {
        "paid"     => :paid_at,
        "canceled" => :canceled_at,
        "failed"   => :failed_at,
        "expired"  => :expired_at
      }

      terminal_statuses.each do |terminal_status, timestamp_col|
        %w[ open pending authorized ].each do |stale_status|
          clear_enqueued_jobs
          recorded_at = 1.hour.ago.change(usec: 0)
          payment = Payment.create!(
            customer: customer, mollie_id: "tr_#{terminal_status}_vs_#{stale_status}",
            status: terminal_status, timestamp_col => recorded_at,
            amount: BigDecimal("10.00"), currency: "EUR", sequence_type: "first",
            amount_refunded: BigDecimal("2.00"), amount_charged_back: BigDecimal("0.00"),
            sync_version: 2
          )

          stale_mp = stub_mollie_payment(
            id: payment.mollie_id, status: stale_status, customer_id: customer.mollie_id,
            sequence_type: "first", amount_value: "99.00", amount_currency: "EUR",
            mandate_id: "mdt_pending_stale",
            amount_refunded: OpenStruct.new(value: "0.00", currency: "EUR"),
            amount_charged_back: OpenStruct.new(value: "5.00", currency: "EUR")
          )

          mandate_refreshed = false

          Mandate.stub(:refresh_pending_from_mollie_payment, ->(*) { mandate_refreshed = true }) do
            result = Payment.record_from_mollie(stale_mp)
            assert_equal terminal_status, result.status
            assert_not result.changed?, "returned record must not have dirty attributes"

            [ 0, nil ].each do |version|
              result = Payment.record_from_mollie(stale_mp, expected_version: version)
              assert_equal terminal_status, result.status
              assert_not result.changed?, "returned record must not have dirty attributes"
            end
          end

          payment.reload
          assert_equal terminal_status, payment.status
          assert_equal recorded_at, payment.public_send(timestamp_col)
          assert_equal BigDecimal("10.00"), payment.amount
          assert_equal BigDecimal("2.00"), payment.amount_refunded
          assert_equal BigDecimal("0.00"), payment.amount_charged_back
          assert_equal 2, payment.sync_version
          assert_no_enqueued_jobs only: NotifyBillableJob
          assert_no_enqueued_jobs only: SyncChargebacksJob
          assert_not mandate_refreshed
        end
      end
    end

    test "record_from_mollie same-status paid updates explicit amounts, syncs chargebacks in both directions, and refreshes pending mandates" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)
      assert_equal "paid", existing.status
      assert_equal 0, existing.sync_version

      # 0 -> 5.00 chargeback + explicit amount updates + pending mandate refresh
      charged_back_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
        mandate_id: "mdt_first123",
        amount_refunded: OpenStruct.new(value: "1.00", currency: "EUR"),
        amount_remaining: OpenStruct.new(value: "4.00", currency: "EUR"),
        amount_captured: OpenStruct.new(value: "10.00", currency: "EUR"),
        amount_charged_back: OpenStruct.new(value: "5.00", currency: "EUR")
      )

      mandate_calls = 0
      Mandate.stub(:refresh_pending_from_mollie_payment, ->(*) { mandate_calls += 1 }) do
        assert_enqueued_jobs 1, only: SyncChargebacksJob do
          assert_enqueued_with job: SyncChargebacksJob, args: [ existing ] do
            Payment.record_from_mollie(charged_back_mp)
          end
        end
      end

      existing.reload
      assert_equal BigDecimal("1.00"), existing.amount_refunded
      assert_equal BigDecimal("4.00"), existing.amount_remaining
      assert_equal BigDecimal("10.00"), existing.amount_captured
      assert_equal BigDecimal("5.00"), existing.amount_charged_back
      assert_equal 1, existing.sync_version
      assert_equal 1, mandate_calls
      assert_no_enqueued_jobs only: NotifyBillableJob

      # nil amounts preserve existing DB values without triggering chargeback sync
      omitted_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "first", amount_value: "10.00", amount_currency: "EUR"
      )
      Mandate.stub(:refresh_pending_from_mollie_payment, nil) do
        assert_no_enqueued_jobs only: SyncChargebacksJob do
          Payment.record_from_mollie(omitted_mp)
        end
      end

      existing.reload
      assert_equal BigDecimal("1.00"), existing.amount_refunded
      assert_equal BigDecimal("4.00"), existing.amount_remaining
      assert_equal BigDecimal("10.00"), existing.amount_captured
      assert_equal BigDecimal("5.00"), existing.amount_charged_back
      assert_equal 2, existing.sync_version

      # 5.00 -> 0.00 chargeback reversal triggers chargeback sync
      reversed_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
        amount_charged_back: OpenStruct.new(value: "0.00", currency: "EUR")
      )
      Mandate.stub(:refresh_pending_from_mollie_payment, nil) do
        assert_enqueued_jobs 1, only: SyncChargebacksJob do
          assert_enqueued_with job: SyncChargebacksJob, args: [ existing ] do
            Payment.record_from_mollie(reversed_mp)
          end
        end
      end

      existing.reload
      assert_equal BigDecimal("0.00"), existing.amount_charged_back
      assert_equal 3, existing.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie fires paid hook once when two concurrent writers observe open to paid" do
      customer = mollie_pay_customers(:acme)
      payment = mollie_pay_payments(:acme_oneoff)
      stale = Payment.find_by!(mollie_id: payment.mollie_id)
      paid_mp = stub_mollie_payment(
        id: payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )

      Payment.record_from_mollie(paid_mp)
      Payment.stub(:find_or_initialize_by, stale) do
        Payment.record_from_mollie(paid_mp)
      end

      assert_equal "paid", payment.reload.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, payment ]
    end

    test "record_from_mollie raises StaleSyncError on tracked paid version mismatch when attributes differ" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)
      existing.update!(sync_version: 2, amount_refunded: BigDecimal("0.00"))

      mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
        amount_refunded: OpenStruct.new(value: "5.00", currency: "EUR")
      )

      assert_raises(MolliePay::StaleSyncError) do
        Payment.record_from_mollie(mp, expected_version: 1)
      end

      existing.reload
      assert_equal BigDecimal("0.00"), existing.amount_refunded
      assert_equal 2, existing.sync_version
    end

    test "record_from_mollie returns reloaded row on tracked paid version mismatch when snapshot already converged" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)
      existing.update!(sync_version: 2, amount_refunded: BigDecimal("5.00"))

      mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
        amount_refunded: OpenStruct.new(value: "5.00", currency: "EUR")
      )

      mandate_called = false
      result = Mandate.stub(:refresh_pending_from_mollie_payment, ->(*) { mandate_called = true }) do
        Payment.record_from_mollie(mp, expected_version: 1)
      end

      assert_equal existing.id, result.id
      assert_not result.changed?
      assert_equal 2, existing.reload.sync_version
      assert_not mandate_called
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie raises StaleSyncError when expected_version nil finds existing non-stale row with differing attributes" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)

      mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )

      assert_raises(MolliePay::StaleSyncError) do
        Payment.record_from_mollie(mp, expected_version: nil)
      end

      assert_equal "open", existing.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie raises RecordNotFound when expected_version is an Integer and row was deleted mid-flight" do
      customer = mollie_pay_customers(:acme)
      mp = stub_mollie_payment(
        id: "tr_deleted_mid_flight", status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "25.00", amount_currency: "EUR"
      )

      assert_raises(ActiveRecord::RecordNotFound) do
        Payment.record_from_mollie(mp, expected_version: 0)
      end

      assert_not Payment.exists?(mollie_id: "tr_deleted_mid_flight")
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie recovers from mollie_id uniqueness validation race and preserves paid status" do
      customer = mollie_pay_customers(:acme)
      winner = Payment.create!(
        customer: customer, mollie_id: "tr_race_taken",
        status: "open", amount: BigDecimal("25.00"), currency: "EUR", sequence_type: "oneoff"
      )
      paid_mp = stub_mollie_payment(
        id: winner.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "25.00", amount_currency: "EUR"
      )

      # Tracked expected_version: nil raises StaleSyncError for job retry
      Payment.stub(:find_or_initialize_by, ->(_) { Payment.new(mollie_id: winner.mollie_id) }) do
        assert_raises(MolliePay::StaleSyncError) do
          Payment.record_from_mollie(paid_mp, expected_version: nil)
        end
      end
      assert_equal "open", winner.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob

      # Direct untracked caller upgrades winner to paid and fires paid hook once
      result = Payment.stub(:find_or_initialize_by, ->(_) { Payment.new(mollie_id: winner.mollie_id) }) do
        Payment.record_from_mollie(paid_mp)
      end

      assert_equal winner.id, result.id
      assert_equal "paid", winner.reload.status
      assert_not_nil winner.paid_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, winner ]
    end

    test "record_from_mollie recovers from database RecordNotUnique insert race and preserves paid status" do
      customer = mollie_pay_customers(:acme)
      winner = Payment.create!(
        customer: customer, mollie_id: "tr_race_db_unique",
        status: "open", amount: BigDecimal("25.00"), currency: "EUR", sequence_type: "oneoff"
      )
      paid_mp = stub_mollie_payment(
        id: winner.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "25.00", amount_currency: "EUR"
      )

      # Simulate validation passing before winner's INSERT commits so SQLite raises RecordNotUnique
      new_unvalidated = ->(_) do
        record = Payment.new(mollie_id: winner.mollie_id)
        record.define_singleton_method(:valid?) { |*| true }
        record
      end

      Payment.stub(:find_or_initialize_by, new_unvalidated) do
        assert_raises(MolliePay::StaleSyncError) do
          Payment.record_from_mollie(paid_mp, expected_version: nil)
        end
      end
      assert_equal "open", winner.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob

      result = Payment.stub(:find_or_initialize_by, new_unvalidated) do
        Payment.record_from_mollie(paid_mp)
      end

      assert_equal winner.id, result.id
      assert_equal "paid", winner.reload.status
      assert_not_nil winner.paid_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, winner ]
    end

    test "record_from_mollie validates status and amount on existing rows" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)

      invalid_status_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "nonsense", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Payment.record_from_mollie(invalid_status_mp) }

      zero_amount_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "0.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Payment.record_from_mollie(zero_amount_mp) }

      five_decimal_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "10.12345", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Payment.record_from_mollie(five_decimal_mp) }

      assert_equal "open", existing.reload.status
      assert_equal BigDecimal("75.00"), existing.amount
      assert_equal 0, existing.sync_version
    end

    test "mark_canceled! transitions open and authorized payments, bumps sync_version, and preserves canceled_at and paid status" do
      open_payment = mollie_pay_payments(:acme_oneoff)
      open_payment.mark_canceled!
      assert_equal "canceled", open_payment.status
      assert_not_nil open_payment.canceled_at
      assert_equal 1, open_payment.sync_version

      original_canceled_at = open_payment.canceled_at
      travel 5.minutes do
        open_payment.mark_canceled!
      end
      assert_equal original_canceled_at, open_payment.canceled_at
      assert_equal 1, open_payment.sync_version

      authorized_payment = mollie_pay_payments(:acme_authorized)
      authorized_payment.mark_canceled!
      assert_equal "canceled", authorized_payment.status
      assert_not_nil authorized_payment.canceled_at
      assert_equal 1, authorized_payment.sync_version

      paid_payment = mollie_pay_payments(:acme_first)
      paid_payment.mark_canceled!
      assert_equal "paid", paid_payment.status
      assert_nil paid_payment.canceled_at
      assert_equal 0, paid_payment.sync_version
    end

    test "record_from_mollie raises StaleSyncError instead of converging when a version-mismatched sync would fill subscription_id" do
      customer = mollie_pay_customers(:acme)
      subscription = mollie_pay_subscriptions(:acme_monthly)
      payment = Payment.create!(
        customer: customer,
        mollie_id: "tr_recurring_late_sub",
        status: "paid",
        paid_at: Time.current,
        amount: BigDecimal("29.00"),
        currency: "EUR",
        sequence_type: "recurring"
      )
      Payment.where(id: payment.id).update_all("sync_version = sync_version + 1")

      mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "29.00",
        amount_currency: "EUR",
        subscription_id: subscription.mollie_id
      )

      assert_raises(MolliePay::StaleSyncError) do
        Payment.record_from_mollie(mp, expected_version: 0)
      end
      assert_nil payment.reload.subscription_id

      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal subscription.id, payment.reload.subscription_id
      assert_equal 2, payment.sync_version

      # Once subscription_id and paid_at are populated, a version-mismatched duplicate converges.
      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal 2, payment.reload.sync_version
    end

    test "record_from_mollie reuses payment id from default_redirect_path when unused and ignores taken ids" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_first)
      previous_redirect_path = MolliePay.configuration.default_redirect_path
      MolliePay.configuration.default_redirect_path = "/payments/:id"

      expected_id = SecureRandom.uuid_v7
      mp = stub_mollie_payment(
        id: "tr_redirect_id_reuse",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "oneoff",
        amount_value: "15.00",
        amount_currency: "EUR",
        redirect_url: "https://example.com/payments/#{expected_id}"
      )

      created = Payment.record_from_mollie(mp)
      assert_equal expected_id, created.id

      taken_mp = stub_mollie_payment(
        id: "tr_redirect_id_taken",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "oneoff",
        amount_value: "15.00",
        amount_currency: "EUR",
        redirect_url: "https://example.com/payments/#{existing.id}"
      )

      separate = Payment.record_from_mollie(taken_mp)
      assert_not_equal existing.id, separate.id
    ensure
      MolliePay.configuration.default_redirect_path = previous_redirect_path
    end

    test "record_from_mollie dispatches hook for won target_status even if a concurrent transition commits before reload" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_payments(:acme_oneoff)

      existing.define_singleton_method(:reload) do |*args|
        Payment.where(id: id).update_all(status: "paid", paid_at: Time.current)
        super(*args)
      end

      authorized_mp = stub_mollie_payment(
        id: existing.mollie_id, status: "authorized", customer_id: customer.mollie_id,
        sequence_type: "oneoff", amount_value: "75.00", amount_currency: "EUR"
      )

      Payment.stub(:find_or_initialize_by, existing) do
        Payment.record_from_mollie(authorized_mp)
      end

      assert_equal "paid", existing.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_authorized, existing ]
    end

    test "attach_checkout_url! fills missing checkout_url once and is a no-op when blank or already set" do
      payment = Payment.create!(
        customer: mollie_pay_customers(:acme),
        mollie_id: "tr_attach_checkout",
        status: "paid",
        paid_at: Time.current,
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "oneoff"
      )

      assert_same payment, payment.attach_checkout_url!(nil)
      assert_same payment, payment.attach_checkout_url!("")
      assert_nil payment.checkout_url
      assert_equal 0, payment.sync_version

      assert_same payment, payment.attach_checkout_url!("https://mollie.com/checkout/first")
      assert_equal "https://mollie.com/checkout/first", payment.checkout_url
      assert_equal 1, payment.sync_version

      assert_same payment, payment.attach_checkout_url!("https://mollie.com/checkout/second")
      assert_equal "https://mollie.com/checkout/first", payment.checkout_url
      assert_equal 1, payment.sync_version
    end

    test "allows zero amount only for first payments and rejects negative or non-first zero amounts" do
      customer = mollie_pay_customers(:acme)

      zero_first = Payment.new(customer: customer, mollie_id: "tr_zero_first_valid", amount: BigDecimal("0"), currency: "EUR", sequence_type: "first")
      assert zero_first.valid?
      zero_first.save!
      assert_equal BigDecimal("0"), zero_first.reload.amount

      negative_first = Payment.new(customer: customer, amount: BigDecimal("-0.01"), currency: "EUR", sequence_type: "first")
      assert_not negative_first.valid?
      assert_not_empty negative_first.errors[:amount]

      five_decimal_first = Payment.new(customer: customer, amount: BigDecimal("0.00001"), currency: "EUR", sequence_type: "first")
      assert_not five_decimal_first.valid?
      assert_not_empty five_decimal_first.errors[:amount]

      nil_first = Payment.new(customer: customer, amount: nil, currency: "EUR", sequence_type: "first")
      assert_not nil_first.valid?
      assert_not_empty nil_first.errors[:amount]

      [ "oneoff", "recurring", nil ].each do |seq|
        zero_payment = Payment.new(customer: customer, amount: BigDecimal("0"), currency: "EUR", sequence_type: seq)
        assert_not zero_payment.valid?, "expected zero amount to be invalid for sequence_type=#{seq.inspect}"
        assert_not_empty zero_payment.errors[:amount]
      end
    end

    test "record_from_mollie syncs zero-amount first payment to paid and records mandate" do
      customer = mollie_pay_customers(:acme)
      open_mp = stub_mollie_payment(
        id: "tr_zero_first_sync",
        status: "open",
        customer_id: customer.mollie_id,
        sequence_type: "first",
        amount_value: "0.00",
        amount_currency: "EUR"
      )

      payment = Payment.record_from_mollie(open_mp)
      assert_equal BigDecimal("0"), payment.amount
      assert_equal "open", payment.status
      assert_equal "first", payment.sequence_type

      paid_mp = stub_mollie_payment(
        id: "tr_zero_first_sync",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "first",
        amount_value: "0.00",
        amount_currency: "EUR",
        mandate_id: "mdt_zero_card"
      )
      mandate_recorded_with = nil

      Mandate.stub(:record_from_mollie_payment, ->(p, mp) { mandate_recorded_with = [ p, mp ] }) do
        Payment.record_from_mollie(paid_mp)
      end

      assert_equal "paid", payment.reload.status
      assert_equal BigDecimal("0"), payment.amount
      assert_not_nil payment.paid_at
      assert_equal [ payment, paid_mp ], mandate_recorded_with
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_first_payment_paid, payment ]

      zero_recurring = stub_mollie_payment(
        id: "tr_zero_recurring_reject",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "0.00",
        amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Payment.record_from_mollie(zero_recurring) }
    end

    test "record_from_mollie stores created_at_mollie from Time and ISO-8601 string on insert" do
      customer = mollie_pay_customers(:acme)
      mollie_time = Time.utc(2026, 2, 10, 8, 30, 0)

      mp_with_time = stub_mollie_payment(
        id: "tr_created_at_time",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: mollie_time
      )
      payment_from_time = Payment.record_from_mollie(mp_with_time)
      assert_equal mollie_time, payment_from_time.reload.created_at_mollie
      assert_operator payment_from_time.created_at_mollie, :<, payment_from_time.created_at

      mp_with_string = stub_mollie_payment(
        id: "tr_created_at_string",
        status: "open",
        customer_id: customer.mollie_id,
        sequence_type: "oneoff",
        amount_value: "15.00",
        amount_currency: "EUR",
        created_at: "2026-03-15T12:00:00+00:00"
      )
      payment_from_string = Payment.record_from_mollie(mp_with_string)
      assert_equal Time.utc(2026, 3, 15, 12, 0, 0), payment_from_string.reload.created_at_mollie
    end

    test "record_from_mollie backfills nil created_at_mollie once and preserves it across later syncs" do
      customer = mollie_pay_customers(:acme)
      payment = Payment.create!(
        customer: customer,
        mollie_id: "tr_created_at_backfill",
        status: "open",
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "recurring"
      )
      assert_nil payment.created_at_mollie

      original_mollie_time = Time.utc(2026, 4, 1, 9, 15, 0)
      paid_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: original_mollie_time
      )
      Payment.record_from_mollie(paid_mp)
      assert_equal original_mollie_time, payment.reload.created_at_mollie

      different_time_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: Time.utc(2026, 5, 1, 10, 0, 0)
      )
      Payment.record_from_mollie(different_time_mp)
      assert_equal original_mollie_time, payment.reload.created_at_mollie

      nil_time_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: nil
      )
      Payment.record_from_mollie(nil_time_mp)
      assert_equal original_mollie_time, payment.reload.created_at_mollie

      minimal_mp = Object.new
      amount = OpenStruct.new(value: "25.00", currency: "EUR")
      {
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount: amount,
        subscription_id: nil,
        amount_refunded: nil,
        amount_remaining: nil,
        amount_captured: nil,
        amount_charged_back: nil
      }.each { |k, v| minimal_mp.define_singleton_method(k) { v } }

      Payment.record_from_mollie(minimal_mp)
      assert_equal original_mollie_time, payment.reload.created_at_mollie
    end

    test "record_from_mollie ignores created_at_mollie on stale status responses" do
      customer = mollie_pay_customers(:acme)
      payment = Payment.create!(
        customer: customer,
        mollie_id: "tr_created_at_stale",
        status: "paid",
        paid_at: Time.current,
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "oneoff",
        sync_version: 2
      )

      stale_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "open",
        customer_id: customer.mollie_id,
        sequence_type: "oneoff",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: Time.utc(2026, 4, 1, 9, 15, 0)
      )

      Payment.record_from_mollie(stale_mp, expected_version: 2)
      payment.reload
      assert_equal "paid", payment.status
      assert_nil payment.created_at_mollie
      assert_equal 2, payment.sync_version
    end

    test "record_from_mollie raises StaleSyncError instead of converging when a version-mismatched sync would fill created_at_mollie" do
      customer = mollie_pay_customers(:acme)
      payment = Payment.create!(
        customer: customer,
        mollie_id: "tr_created_at_version_race",
        status: "paid",
        paid_at: Time.current,
        amount: BigDecimal("29.00"),
        currency: "EUR",
        sequence_type: "recurring"
      )
      Payment.where(id: payment.id).update_all("sync_version = sync_version + 1")

      mollie_time = Time.utc(2026, 4, 2, 11, 0, 0)
      mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        amount_value: "29.00",
        amount_currency: "EUR",
        created_at: mollie_time
      )

      assert_raises(MolliePay::StaleSyncError) do
        Payment.record_from_mollie(mp, expected_version: 0)
      end
      assert_nil payment.reload.created_at_mollie

      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal mollie_time, payment.reload.created_at_mollie
      assert_equal 2, payment.sync_version

      # Once created_at_mollie is populated, a version-mismatched duplicate converges.
      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal 2, payment.reload.sync_version
    end

    test "record_from_mollie links existing customer mandate on insert and update, ignoring unknown or foreign mandates" do
      customer = mollie_pay_customers(:acme)
      mandate = mollie_pay_mandates(:acme_mandate)

      other_org = Organization.create!(name: "Other Org", email: "other-mandate@example.com")
      other_customer = Customer.create!(owner: other_org, mollie_id: "cst_other_mandate")
      other_mandate = Mandate.create!(customer: other_customer, mollie_id: "mdt_other_cust", status: "valid", method: "directdebit")

      mp_insert = stub_mollie_payment(
        id: "tr_recurring_mandate_insert", status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
        mandate_id: mandate.mollie_id
      )
      inserted = Payment.record_from_mollie(mp_insert)
      assert_equal mandate, inserted.reload.mandate

      unlinked = Payment.create!(
        customer: customer, mollie_id: "tr_recurring_mandate_backfill", status: "open",
        sequence_type: "recurring", amount: BigDecimal("25.00"), currency: "EUR"
      )
      mp_backfill = stub_mollie_payment(
        id: unlinked.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
        mandate_id: mandate.mollie_id
      )
      Payment.record_from_mollie(mp_backfill)
      assert_equal mandate, unlinked.reload.mandate

      mp_unknown = stub_mollie_payment(
        id: "tr_recurring_mandate_unknown", status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
        mandate_id: "mdt_does_not_exist"
      )
      assert_nil Payment.record_from_mollie(mp_unknown).reload.mandate_id

      mp_foreign = stub_mollie_payment(
        id: "tr_recurring_mandate_foreign", status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
        mandate_id: other_mandate.mollie_id
      )
      assert_nil Payment.record_from_mollie(mp_foreign).reload.mandate_id
    end

    test "record_from_mollie preserves write-once mandate_id across different, nil, or omitted mandate_id" do
      customer = mollie_pay_customers(:acme)
      first_mandate = mollie_pay_mandates(:acme_mandate)
      second_mandate = Mandate.create!(customer: customer, mollie_id: "mdt_second_write_once", status: "valid", method: "directdebit")

      payment = Payment.create!(
        customer: customer, mandate: first_mandate, mollie_id: "tr_mandate_write_once",
        status: "paid", paid_at: Time.current, sequence_type: "recurring",
        amount: BigDecimal("25.00"), currency: "EUR"
      )

      Payment.record_from_mollie(
        stub_mollie_payment(
          id: payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
          sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
          mandate_id: second_mandate.mollie_id
        )
      )
      assert_equal first_mandate, payment.reload.mandate

      Payment.record_from_mollie(
        stub_mollie_payment(
          id: payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
          sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
          mandate_id: nil
        )
      )
      assert_equal first_mandate, payment.reload.mandate

      minimal_mp = Object.new
      amount = OpenStruct.new(value: "25.00", currency: "EUR")
      {
        id: payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount: amount, subscription_id: nil,
        amount_refunded: nil, amount_remaining: nil, amount_captured: nil,
        amount_charged_back: nil
      }.each { |k, v| minimal_mp.define_singleton_method(k) { v } }

      Payment.record_from_mollie(minimal_mp)
      assert_equal first_mandate, payment.reload.mandate
    end

    test "record_from_mollie ignores mandate_id on stale status responses" do
      customer = mollie_pay_customers(:acme)
      mandate = mollie_pay_mandates(:acme_mandate)
      payment = Payment.create!(
        customer: customer, mollie_id: "tr_mandate_stale", status: "paid",
        paid_at: Time.current, sequence_type: "recurring",
        amount: BigDecimal("25.00"), currency: "EUR", sync_version: 2
      )

      stale_mp = stub_mollie_payment(
        id: payment.mollie_id, status: "open", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "25.00", amount_currency: "EUR",
        mandate_id: mandate.mollie_id
      )

      Payment.record_from_mollie(stale_mp, expected_version: 2)
      payment.reload
      assert_equal "paid", payment.status
      assert_nil payment.mandate_id
      assert_equal 2, payment.sync_version
    end

    test "record_from_mollie raises StaleSyncError instead of converging when a version-mismatched sync would fill mandate_id" do
      customer = mollie_pay_customers(:acme)
      mandate = mollie_pay_mandates(:acme_mandate)
      payment = Payment.create!(
        customer: customer, mollie_id: "tr_mandate_version_race", status: "paid",
        paid_at: Time.current, sequence_type: "recurring",
        amount: BigDecimal("29.00"), currency: "EUR"
      )
      Payment.where(id: payment.id).update_all("sync_version = sync_version + 1")

      mp = stub_mollie_payment(
        id: payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
        sequence_type: "recurring", amount_value: "29.00", amount_currency: "EUR",
        mandate_id: mandate.mollie_id
      )

      assert_raises(MolliePay::StaleSyncError) do
        Payment.record_from_mollie(mp, expected_version: 0)
      end
      assert_nil payment.reload.mandate_id

      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal mandate, payment.reload.mandate
      assert_equal 2, payment.sync_version

      Payment.record_from_mollie(mp, expected_version: 1)
      assert_equal 2, payment.reload.sync_version
    end

    test "record_from_mollie links newly fetched valid, pending, and zero-amount first-payment mandates" do
      customer = mollie_pay_customers(:acme)

      open_payment = Payment.create!(
        customer: customer, mollie_id: "tr_first_mandate_valid", status: "open",
        sequence_type: "first", amount: BigDecimal("10.00"), currency: "EUR"
      )
      valid_mm = OpenStruct.new(id: "mdt_first_valid_1", status: "valid", method: "directdebit")
      Mollie::Customer::Mandate.stub(:get, valid_mm) do
        Payment.record_from_mollie(
          stub_mollie_payment(
            id: open_payment.mollie_id, status: "paid", customer_id: customer.mollie_id,
            sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
            mandate_id: valid_mm.id
          )
        )
      end
      assert_equal Mandate.find_by!(mollie_id: valid_mm.id), open_payment.reload.mandate

      pending_mm = OpenStruct.new(id: "mdt_first_pending_0", status: "pending", method: "creditcard")
      inserted_payment = nil
      Mollie::Customer::Mandate.stub(:get, pending_mm) do
        inserted_payment = Payment.record_from_mollie(
          stub_mollie_payment(
            id: "tr_first_zero_pending", status: "paid", customer_id: customer.mollie_id,
            sequence_type: "first", amount_value: "0.00", amount_currency: "EUR",
            mandate_id: pending_mm.id
          )
        )
      end
      pending_mandate = Mandate.find_by!(mollie_id: pending_mm.id)
      assert_equal "pending", pending_mandate.status
      assert_equal pending_mandate, inserted_payment.reload.mandate

      api_called = false
      Mollie::Customer::Mandate.stub(:get, ->(*) { api_called = true }) do
        no_mandate_payment = Payment.record_from_mollie(
          stub_mollie_payment(
            id: "tr_first_no_mandate", status: "paid", customer_id: customer.mollie_id,
            sequence_type: "first", amount_value: "10.00", amount_currency: "EUR",
            mandate_id: nil
          )
        )
        assert_nil no_mandate_payment.reload.mandate_id
      end
      assert_not api_called
    end

    test "attach_mandate! is write-once, rejects unsaved or foreign mandates, and returns self" do
      customer = mollie_pay_customers(:acme)
      mandate = mollie_pay_mandates(:acme_mandate)
      second_mandate = Mandate.create!(customer: customer, mollie_id: "mdt_attach_second", status: "valid", method: "directdebit")

      other_org = Organization.create!(name: "Other Attach Org", email: "other-attach@example.com")
      other_customer = Customer.create!(owner: other_org, mollie_id: "cst_other_attach")
      foreign_mandate = Mandate.create!(customer: other_customer, mollie_id: "mdt_attach_foreign", status: "valid", method: "directdebit")

      payment = Payment.create!(
        customer: customer, mollie_id: "tr_attach_mandate", status: "paid",
        sequence_type: "first", amount: BigDecimal("10.00"), currency: "EUR"
      )
      assert_equal 0, payment.sync_version

      assert_same payment, payment.attach_mandate!(nil)
      assert_nil payment.reload.mandate_id
      assert_equal 0, payment.sync_version

      unsaved = Mandate.new(customer: customer, mollie_id: "mdt_unsaved", status: "valid", method: "directdebit")
      assert_raises(MolliePay::Error) { payment.attach_mandate!(unsaved) }
      assert_nil payment.reload.mandate_id
      assert_equal 0, payment.sync_version

      assert_raises(MolliePay::Error) { payment.attach_mandate!(foreign_mandate) }
      assert_nil payment.reload.mandate_id
      assert_equal 0, payment.sync_version

      assert_same payment, payment.attach_mandate!(mandate)
      assert_equal mandate, payment.reload.mandate
      assert_equal 1, payment.sync_version

      assert_same payment, payment.attach_mandate!(second_mandate)
      assert_equal mandate, payment.reload.mandate
      assert_equal 1, payment.sync_version
    end

    test "synced_with_mollie? returns true for converged or strictly stale recurring payments" do
      customer = mollie_pay_customers(:acme)
      subscription = mollie_pay_subscriptions(:acme_monthly)
      mollie_time = Time.utc(2026, 4, 1, 10, 0, 0)
      payment = Payment.create!(
        customer: customer,
        subscription: subscription,
        mollie_id: "tr_synced_check",
        status: "paid",
        paid_at: Time.current,
        created_at_mollie: mollie_time,
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "recurring",
        amount_refunded: BigDecimal("0.00"),
        amount_charged_back: BigDecimal("0.00")
      )

      matching_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        subscription_id: subscription.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: mollie_time
      )
      assert Payment.synced_with_mollie?(payment, matching_mp, customer: customer)

      stale_mp = stub_mollie_payment(
        id: payment.mollie_id,
        status: "pending",
        customer_id: customer.mollie_id,
        subscription_id: subscription.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: mollie_time
      )
      assert Payment.synced_with_mollie?(payment, stale_mp, customer: customer)
    end

    test "synced_with_mollie? returns false when status, tracked amounts, coalesce fields, or first-payment mandate refresh need syncing" do
      customer = mollie_pay_customers(:acme)
      subscription = mollie_pay_subscriptions(:acme_monthly)
      mollie_time = Time.utc(2026, 4, 1, 10, 0, 0)
      payment = Payment.create!(
        customer: customer,
        subscription: subscription,
        mollie_id: "tr_unsynced_check",
        status: "paid",
        paid_at: Time.current,
        created_at_mollie: mollie_time,
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "recurring",
        amount_refunded: BigDecimal("0.00"),
        amount_charged_back: BigDecimal("25.00")
      )

      base_args = {
        id: payment.mollie_id,
        status: "paid",
        customer_id: customer.mollie_id,
        subscription_id: subscription.mollie_id,
        sequence_type: "recurring",
        amount_value: "25.00",
        amount_currency: "EUR",
        created_at: mollie_time
      }

      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, amount_refunded: OpenStruct.new(value: "10.00", currency: "EUR")),
        customer: customer
      )

      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, amount_charged_back: OpenStruct.new(value: "0.00", currency: "EUR")),
        customer: customer
      )

      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, amount_captured: OpenStruct.new(value: "25.00", currency: "EUR")),
        customer: customer
      )

      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, amount_remaining: OpenStruct.new(value: "15.00", currency: "EUR")),
        customer: customer
      )

      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, status: "nonsense"),
        customer: customer
      )

      pending_payment = Payment.create!(
        customer: customer,
        subscription: subscription,
        mollie_id: "tr_unsynced_pending",
        status: "pending",
        created_at_mollie: mollie_time,
        amount: BigDecimal("25.00"),
        currency: "EUR",
        sequence_type: "recurring"
      )
      assert_not Payment.synced_with_mollie?(
        pending_payment,
        stub_mollie_payment(**base_args, id: pending_payment.mollie_id, status: "failed"),
        customer: customer
      )

      payment.update_columns(created_at_mollie: nil)
      assert_not Payment.synced_with_mollie?(payment, stub_mollie_payment(**base_args), customer: customer)

      payment.update_columns(created_at_mollie: mollie_time, paid_at: nil)
      assert_not Payment.synced_with_mollie?(payment, stub_mollie_payment(**base_args), customer: customer)

      payment.update_columns(paid_at: Time.current, subscription_id: nil)
      assert_not Payment.synced_with_mollie?(payment, stub_mollie_payment(**base_args), customer: customer)

      mandate = mollie_pay_mandates(:acme_mandate)
      payment.update_columns(subscription_id: subscription.id, mandate_id: nil)
      assert_not Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, mandate_id: mandate.mollie_id),
        customer: customer
      )
      payment.update_columns(mandate_id: mandate.id)
      assert Payment.synced_with_mollie?(
        payment,
        stub_mollie_payment(**base_args, mandate_id: mandate.mollie_id),
        customer: customer
      )

      paid_first = Payment.create!(
        customer: customer,
        mollie_id: "tr_unsynced_first",
        status: "paid",
        paid_at: Time.current,
        created_at_mollie: mollie_time,
        amount: BigDecimal("0.00"),
        currency: "EUR",
        sequence_type: "first"
      )
      assert_not Payment.synced_with_mollie?(
        paid_first,
        stub_mollie_payment(
          id: paid_first.mollie_id,
          status: "paid",
          customer_id: customer.mollie_id,
          sequence_type: "first",
          amount_value: "0.00",
          amount_currency: "EUR",
          created_at: mollie_time
        ),
        customer: customer
      )
    end

    private

    def stub_mollie_payment(id:, status:, customer_id:, sequence_type:, amount_value:, amount_currency:,
                            mandate_id: nil, subscription_id: nil, amount_refunded: nil, amount_remaining: nil,
                            amount_captured: nil, amount_charged_back: nil, redirect_url: nil, created_at: nil)
      amount = OpenStruct.new(value: amount_value, currency: amount_currency)
      OpenStruct.new(
        id:                  id,
        status:              status,
        customer_id:         customer_id,
        sequence_type:       sequence_type,
        amount:              amount,
        mandate_id:          mandate_id,
        subscription_id:     subscription_id,
        amount_refunded:     amount_refunded,
        amount_remaining:    amount_remaining,
        amount_captured:     amount_captured,
        amount_charged_back: amount_charged_back,
        redirect_url:        redirect_url,
        created_at:          created_at
      )
    end
  end
end
