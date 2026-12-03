require "test_helper"

module MolliePay
  class SubscriptionTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "active? reflects status" do
      assert mollie_pay_subscriptions(:acme_monthly).active?
    end

    test "active scope returns active subscriptions" do
      assert_includes Subscription.active, mollie_pay_subscriptions(:acme_monthly)
    end

    test "requires valid status" do
      sub = mollie_pay_subscriptions(:acme_monthly)
      sub.status = "nonsense"
      assert_not sub.valid?
    end

    test "requires positive amount" do
      sub = mollie_pay_subscriptions(:acme_monthly)
      sub.amount = 0
      assert_not sub.valid?
    end

    test "record_from_mollie creates subscription from mollie object" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      mollie_sub = stub_mollie_subscription(
        id:          "sub_new456",
        status:      "active",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "30.00",
        amount_currency: "EUR"
      )

      subscription = Subscription.record_from_mollie(mollie_sub)

      assert_equal "sub_new456", subscription.mollie_id
      assert_equal "active", subscription.status
      assert_equal BigDecimal("30.00"), subscription.amount
      assert_equal "1 month", subscription.interval
    end

    test "record_from_mollie updates existing subscription" do
      existing = mollie_pay_subscriptions(:acme_monthly)

      mollie_sub = stub_mollie_subscription(
        id:          existing.mollie_id,
        status:      "canceled",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "25.00",
        amount_currency: "EUR"
      )

      Subscription.record_from_mollie(mollie_sub)

      assert_equal "canceled", existing.reload.status
      assert_not_nil existing.canceled_at
    end

    test "record_from_mollie calls canceled hook on billable" do
      existing = mollie_pay_subscriptions(:acme_monthly)

      mollie_sub = stub_mollie_subscription(
        id:          existing.mollie_id,
        status:      "canceled",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "25.00",
        amount_currency: "EUR"
      )

      Subscription.record_from_mollie(mollie_sub)

      assert_equal "canceled", existing.reload.status
      assert_enqueued_with job: NotifyBillableJob, args: [ existing.customer.owner, :on_mollie_subscription_canceled, existing ]
    end

    test "notify_billable enqueues the suspended and completed hooks" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      owner = subscription.customer.owner

      { "suspended" => :on_mollie_subscription_suspended, "completed" => :on_mollie_subscription_completed }.each do |status, hook|
        subscription.status = status
        subscription.notify_billable

        assert_enqueued_with job: NotifyBillableJob, args: [ owner, hook, subscription ]
      end
    end

    test "name validates presence" do
      sub = mollie_pay_subscriptions(:acme_monthly)
      sub.name = ""
      assert_not sub.valid?
      assert_includes sub.errors[:name], "can't be blank"
    end

    test "named scope filters by name" do
      assert_includes Subscription.named("default"), mollie_pay_subscriptions(:acme_monthly)
      assert_includes Subscription.named("analytics_addon"), mollie_pay_subscriptions(:acme_addon)
      assert_empty Subscription.named("nonexistent")
    end

    test "record_from_mollie preserves existing name" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      assert_equal "default", existing.name

      mollie_sub = stub_mollie_subscription(
        id:          existing.mollie_id,
        status:      "active",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "25.00",
        amount_currency: "EUR"
      )

      Subscription.record_from_mollie(mollie_sub)

      assert_equal "default", existing.reload.name
    end

    test "record_from_mollie reads name from metadata for new records" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      mollie_sub = stub_mollie_subscription(
        id:          "sub_from_webhook",
        status:      "active",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "30.00",
        amount_currency: "EUR",
        metadata:    { "mollie_pay_name" => "premium" }
      )

      subscription = Subscription.record_from_mollie(mollie_sub)

      assert_equal "premium", subscription.name
    end

    test "record_from_mollie defaults name to 'default' without metadata" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      mollie_sub = stub_mollie_subscription(
        id:          "sub_no_meta",
        status:      "active",
        customer_id: mollie_pay_customers(:acme).mollie_id,
        interval:    "1 month",
        amount_value: "20.00",
        amount_currency: "EUR"
      )

      subscription = Subscription.record_from_mollie(mollie_sub)

      assert_equal "default", subscription.name
    end

    test "mollie_record fetches the subscription through its customer" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = subscription.customer.mollie_id
      stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}")
        .to_return(status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id),
                   headers: { "Content-Type" => "application/hal+json" })

      assert_equal Date.new(2026, 4, 15), subscription.mollie_record.next_payment_date
    end

    test "ALLOWED_FROM covers every status without self-edges or terminal egress" do
      assert_equal Subscription::STATUSES.sort, Subscription::ALLOWED_FROM.keys.sort

      Subscription::ALLOWED_FROM.each do |status, predecessors|
        assert_not_includes predecessors, status
        assert_empty predecessors - Subscription::STATUSES
      end

      all_predecessors = Subscription::ALLOWED_FROM.values.flatten
      assert_not_includes all_predecessors, "canceled"
      assert_not_includes all_predecessors, "completed"
    end

    test "record_from_mollie supports full lifecycle transitions while preserving name and bumping sync_version" do
      customer = mollie_pay_customers(:acme)

      pending_sub = stub_mollie_subscription(
        id: "sub_lifecycle_1", status: "pending", customer_id: customer.mollie_id,
        interval: "1 month", amount_value: "19.00", amount_currency: "EUR",
        metadata: { "mollie_pay_name" => "pro" }
      )
      sub = Subscription.record_from_mollie(pending_sub)
      assert_equal "pending", sub.status
      assert_equal "pro", sub.name
      assert_equal 0, sub.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob

      Subscription.record_from_mollie(
        stub_mollie_subscription(
          id: "sub_lifecycle_1", status: "active", customer_id: customer.mollie_id,
          interval: "1 month", amount_value: "19.00", amount_currency: "EUR"
        )
      )
      assert_equal "active", sub.reload.status
      assert_equal "pro", sub.name
      assert_equal 1, sub.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob

      Subscription.record_from_mollie(
        stub_mollie_subscription(
          id: "sub_lifecycle_1", status: "suspended", customer_id: customer.mollie_id,
          interval: "1 month", amount_value: "19.00", amount_currency: "EUR"
        )
      )
      assert_equal "suspended", sub.reload.status
      assert_equal "pro", sub.name
      assert_equal 2, sub.sync_version
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_suspended, sub ]

      clear_enqueued_jobs
      Subscription.record_from_mollie(
        stub_mollie_subscription(
          id: "sub_lifecycle_1", status: "active", customer_id: customer.mollie_id,
          interval: "1 month", amount_value: "19.00", amount_currency: "EUR"
        )
      )
      assert_equal "active", sub.reload.status
      assert_equal "pro", sub.name
      assert_equal 3, sub.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob

      Subscription.record_from_mollie(
        stub_mollie_subscription(
          id: "sub_lifecycle_1", status: "canceled", customer_id: customer.mollie_id,
          interval: "1 month", amount_value: "19.00", amount_currency: "EUR"
        )
      )
      assert_equal "canceled", sub.reload.status
      assert_equal "pro", sub.name
      assert_not_nil sub.canceled_at
      assert_equal 4, sub.sync_version
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_canceled, sub ]

      clear_enqueued_jobs
      addon = mollie_pay_subscriptions(:acme_addon)
      Subscription.record_from_mollie(
        stub_mollie_subscription(
          id: addon.mollie_id, status: "completed", customer_id: customer.mollie_id,
          interval: "1 month", amount_value: "10.00", amount_currency: "EUR"
        )
      )
      assert_equal "completed", addon.reload.status
      assert_equal 1, addon.sync_version
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_completed, addon ]
    end

    test "record_from_mollie ignores stale statuses landing on canceled or completed even with mismatched expected_version" do
      %w[ canceled completed ].each do |terminal_status|
        existing = mollie_pay_subscriptions(:acme_monthly)
        original_canceled_at = terminal_status == "canceled" ? 1.day.ago.change(usec: 0) : nil
        existing.update_columns(
          status:       terminal_status,
          amount:       BigDecimal("25.00"),
          interval:     "1 month",
          canceled_at:  original_canceled_at,
          sync_version: 2
        )

        %w[ pending active suspended ].each do |stale_status|
          stale = stub_mollie_subscription(
            id:              existing.mollie_id,
            status:          stale_status,
            customer_id:     existing.customer.mollie_id,
            interval:        "1 year",
            amount_value:    "99.00",
            amount_currency: "EUR"
          )

          [ Subscription.record_from_mollie(stale), Subscription.record_from_mollie(stale, expected_version: 0) ].each do |result|
            assert_equal terminal_status, result.status
            assert_equal BigDecimal("25.00"), result.amount
            assert_equal "1 month", result.interval
            assert_not result.changed?
          end

          assert_equal terminal_status, existing.reload.status
          assert_equal BigDecimal("25.00"), existing.amount
          assert_equal "1 month", existing.interval
          if original_canceled_at
            assert_equal original_canceled_at, existing.canceled_at
          else
            assert_nil existing.canceled_at
          end
          assert_equal 2, existing.sync_version
          assert_no_enqueued_jobs only: NotifyBillableJob
        end
      end
    end

    test "record_from_mollie raises StaleSyncError when tracked expected_version mismatches on suspended vs stale active" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      existing.update_columns(status: "suspended", sync_version: 1)

      stale_active = stub_mollie_subscription(
        id:              existing.mollie_id,
        status:          "active",
        customer_id:     existing.customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      assert_raises(StaleSyncError) do
        Subscription.record_from_mollie(stale_active, expected_version: 0)
      end

      assert_equal "suspended", existing.reload.status
      assert_equal 1, existing.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie raises StaleSyncError when tracked expected_version mismatches on pending after record_swap!" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      existing.update_columns(status: "pending", amount: BigDecimal("25.00"), interval: "1 month", sync_version: 0)

      existing.record_swap!(amount: BigDecimal("40.00"), interval: "3 months")
      assert_equal 1, existing.sync_version

      stale_pre_swap = stub_mollie_subscription(
        id:              existing.mollie_id,
        status:          "active",
        customer_id:     existing.customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      assert_raises(StaleSyncError) do
        Subscription.record_from_mollie(stale_pre_swap, expected_version: 0)
      end

      assert_equal "pending", existing.reload.status
      assert_equal BigDecimal("40.00"), existing.amount
      assert_equal "3 months", existing.interval
      assert_equal 1, existing.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie increments sync_version on same-status active update without firing hooks" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      assert_equal 0, existing.sync_version

      same_active = stub_mollie_subscription(
        id:              existing.mollie_id,
        status:          "active",
        customer_id:     existing.customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      result = Subscription.record_from_mollie(same_active, expected_version: 0)

      assert_equal "active", result.status
      assert_equal 1, result.sync_version
      assert_equal 1, existing.reload.sync_version
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie returns reloaded row without raising StaleSyncError on identical-snapshot version mismatch" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      existing.update_columns(status: "active", amount: BigDecimal("25.00"), interval: "1 month", sync_version: 2)

      identical = stub_mollie_subscription(
        id:              existing.mollie_id,
        status:          "active",
        customer_id:     existing.customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      result = Subscription.record_from_mollie(identical, expected_version: 0)

      assert_equal existing.id, result.id
      assert_equal "active", result.status
      assert_equal 2, result.sync_version
      assert_not result.changed?
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie raises RecordNotFound when tracked expected_version integer hits a deleted row" do
      customer = mollie_pay_customers(:acme)
      deleted_sub = stub_mollie_subscription(
        id:              "sub_deleted_mid_flight",
        status:          "active",
        customer_id:     customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      assert_raises(ActiveRecord::RecordNotFound) do
        Subscription.record_from_mollie(deleted_sub, expected_version: 0)
      end

      assert_nil Subscription.find_by(mollie_id: "sub_deleted_mid_flight")
    end

    test "record_from_mollie raises StaleSyncError when tracked expected_version nil hits a concurrently inserted differing row" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      customer = mollie_pay_customers(:acme)
      winner = Subscription.create!(
        customer: customer, mollie_id: "sub_nil_race", status: "pending",
        amount: BigDecimal("25.00"), currency: "EUR", interval: "1 month", name: "default"
      )
      incoming = stub_mollie_subscription(
        id: "sub_nil_race", status: "active", customer_id: customer.mollie_id,
        interval: "1 month", amount_value: "25.00", amount_currency: "EUR"
      )

      assert_raises(StaleSyncError) do
        Subscription.record_from_mollie(incoming, expected_version: nil)
      end

      assert_equal "pending", winner.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie enqueues canceled hook when inserting a brand-new canceled subscription" do
      customer = mollie_pay_customers(:acme)
      canceled = stub_mollie_subscription(
        id: "sub_new_canceled", status: "canceled", customer_id: customer.mollie_id,
        interval: "1 month", amount_value: "25.00", amount_currency: "EUR"
      )

      sub = Subscription.record_from_mollie(canceled)

      assert_equal "canceled", sub.status
      assert_not_nil sub.canceled_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_canceled, sub ]
    end

    test "record_from_mollie fires canceled hook once when two concurrent writers see active" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      stale = Subscription.find(existing.id)
      canceled = stub_mollie_subscription(
        id:              existing.mollie_id,
        status:          "canceled",
        customer_id:     existing.customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )
      canceled_ids = []
      Organization.define_method(:on_mollie_subscription_canceled) { |sub| canceled_ids << sub.mollie_id }

      perform_enqueued_jobs(only: NotifyBillableJob) do
        Subscription.record_from_mollie(canceled)
        original_canceled_at = existing.reload.canceled_at

        Subscription.stub(:find_or_initialize_by, stale) do
          Subscription.record_from_mollie(canceled)
        end

        assert_equal original_canceled_at, existing.reload.canceled_at
      end

      assert_equal [ existing.mollie_id ], canceled_ids
      assert_equal "canceled", existing.reload.status
    ensure
      Organization.remove_method(:on_mollie_subscription_canceled)
    end

    test "record_from_mollie recovers from mollie_id uniqueness RecordInvalid on concurrent insert" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      customer = mollie_pay_customers(:acme)
      winner = Subscription.create!(
        customer: customer, mollie_id: "sub_insert_invalid", status: "pending",
        amount: BigDecimal("25.00"), currency: "EUR", interval: "1 month", name: "default"
      )

      canceled = stub_mollie_subscription(
        id:              "sub_insert_invalid",
        status:          "canceled",
        customer_id:     customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      result = Subscription.stub(:find_or_initialize_by, Subscription.new(mollie_id: "sub_insert_invalid")) do
        Subscription.record_from_mollie(canceled)
      end

      assert_equal winner.id, result.id
      assert_equal "canceled", winner.reload.status
      assert_not_nil winner.canceled_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_canceled, winner ]
    end

    test "record_from_mollie recovers from database RecordNotUnique on concurrent insert" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      customer = mollie_pay_customers(:acme)
      winner = Subscription.create!(
        customer: customer, mollie_id: "sub_insert_unique", status: "pending",
        amount: BigDecimal("25.00"), currency: "EUR", interval: "1 month", name: "default"
      )
      new_sub = Subscription.new(mollie_id: "sub_insert_unique")
      new_sub.define_singleton_method(:valid?) { |*| true }

      canceled = stub_mollie_subscription(
        id:              "sub_insert_unique",
        status:          "canceled",
        customer_id:     customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      result = Subscription.stub(:find_or_initialize_by, new_sub) do
        Subscription.record_from_mollie(canceled)
      end

      assert_equal winner.id, result.id
      assert_equal "canceled", winner.reload.status
      assert_not_nil winner.canceled_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_canceled, winner ]
    end

    test "record_from_mollie re-raises RecordNotUnique on active partial unique index collision for a different mollie_id" do
      customer = mollie_pay_customers(:acme)
      competing = stub_mollie_subscription(
        id:              "sub_different_default",
        status:          "active",
        customer_id:     customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      assert_raises(ActiveRecord::RecordNotUnique) do
        Subscription.record_from_mollie(competing)
      end
    end

    test "record_from_mollie bubbles up RecordNotUnique when suspended to active update collides with a replacement active subscription" do
      customer = mollie_pay_customers(:acme)
      suspended = Subscription.create!(
        customer: customer, mollie_id: "sub_old_suspended", status: "suspended",
        amount: BigDecimal("25.00"), currency: "EUR", interval: "1 month", name: "default"
      )

      reactivated = stub_mollie_subscription(
        id:              suspended.mollie_id,
        status:          "active",
        customer_id:     customer.mollie_id,
        interval:        "1 month",
        amount_value:    "25.00",
        amount_currency: "EUR"
      )

      assert_raises(ActiveRecord::RecordNotUnique) do
        Subscription.record_from_mollie(reactivated)
      end

      assert_equal "suspended", suspended.reload.status
    end

    test "record_from_mollie raises RecordInvalid for invalid status or amount on existing subscription" do
      existing = mollie_pay_subscriptions(:acme_monthly)

      invalid_status = stub_mollie_subscription(
        id: existing.mollie_id, status: "nonsense", customer_id: existing.customer.mollie_id,
        interval: "1 month", amount_value: "25.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Subscription.record_from_mollie(invalid_status) }

      zero_amount = stub_mollie_subscription(
        id: existing.mollie_id, status: "active", customer_id: existing.customer.mollie_id,
        interval: "1 month", amount_value: "0.00", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Subscription.record_from_mollie(zero_amount) }

      too_precise = stub_mollie_subscription(
        id: existing.mollie_id, status: "active", customer_id: existing.customer.mollie_id,
        interval: "1 month", amount_value: "10.12345", amount_currency: "EUR"
      )
      assert_raises(ActiveRecord::RecordInvalid) { Subscription.record_from_mollie(too_precise) }

      assert_equal "active", existing.reload.status
      assert_equal BigDecimal("25.00"), existing.amount
    end

    test "mark_canceled! transitions non-terminal subscription, yields once on transition, bumps sync_version, and preserves terminal states" do
      active = mollie_pay_subscriptions(:acme_monthly)
      assert_equal 0, active.sync_version

      yielded = []
      returned = active.mark_canceled! { |sub| yielded << sub }
      assert_same active, returned
      assert_equal [ active ], yielded
      assert_equal "canceled", active.status
      assert_not_nil active.canceled_at
      assert_equal 1, active.sync_version

      original_canceled_at = active.canceled_at
      active.mark_canceled! { |sub| yielded << sub }
      assert_equal [ active ], yielded
      assert_equal original_canceled_at, active.canceled_at
      assert_equal 1, active.sync_version

      completed = mollie_pay_subscriptions(:acme_addon)
      completed.update_columns(status: "completed", canceled_at: nil, sync_version: 2)
      completed.mark_canceled! { |sub| yielded << sub }
      assert_equal [ active ], yielded
      assert_equal "completed", completed.status
      assert_nil completed.canceled_at
      assert_equal 2, completed.sync_version

      pending_sub = Subscription.create!(
        customer: mollie_pay_customers(:acme),
        mollie_id: "sub_pending_cancel_yield",
        status: "pending",
        amount: BigDecimal("15.00"),
        currency: "EUR",
        interval: "1 month",
        name: "pending_addon"
      )
      returned_without_block = pending_sub.mark_canceled!
      assert_same pending_sub, returned_without_block
      assert_equal "canceled", pending_sub.status
      assert_not_nil pending_sub.canceled_at
    end

    test "record_swap! updates active or pending subscription, bumps sync_version, validates inputs, and preserves terminal states" do
      active = mollie_pay_subscriptions(:acme_monthly)
      yielded = 0
      returned = active.record_swap!(amount: BigDecimal("49.00"), interval: "1 year") { yielded += 1 }
      assert_same active, returned
      assert_equal 1, yielded
      assert_equal BigDecimal("49.00"), active.amount
      assert_equal "1 year", active.interval
      assert_equal 1, active.sync_version

      assert_raises(ActiveRecord::RecordInvalid) { active.record_swap!(amount: BigDecimal("0"), interval: "1 year") }
      assert_raises(ActiveRecord::RecordInvalid) { active.record_swap!(amount: BigDecimal("10.12345"), interval: "1 year") }
      assert_raises(ActiveRecord::RecordInvalid) { active.record_swap!(amount: BigDecimal("49.00"), interval: "") }
      assert_equal BigDecimal("49.00"), active.reload.amount

      active.mark_canceled!
      version_after_cancel = active.sync_version
      active.record_swap!(amount: BigDecimal("99.00"), interval: "2 years") { yielded += 1 }
      assert_equal 1, yielded
      assert_equal BigDecimal("49.00"), active.amount
      assert_equal "1 year", active.interval
      assert_equal version_after_cancel, active.sync_version
      assert_not active.changed?
    end

    test "record_from_mollie dispatches hook for won target_status even if a concurrent cancel commits before reload" do
      customer = mollie_pay_customers(:acme)
      existing = mollie_pay_subscriptions(:acme_monthly)

      existing.define_singleton_method(:reload) do |*args|
        Subscription.where(id: id).update_all(status: "canceled", canceled_at: Time.current)
        super(*args)
      end

      suspended_ms = stub_mollie_subscription(
        id: existing.mollie_id, status: "suspended", customer_id: customer.mollie_id,
        interval: "1 month", amount_value: "29.00", amount_currency: "EUR"
      )

      Subscription.stub(:find_or_initialize_by, existing) do
        Subscription.record_from_mollie(suspended_ms)
      end

      assert_equal "canceled", existing.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_suspended, existing ]
    end

    private

      def stub_mollie_subscription(id:, status:, customer_id:, interval:, amount_value:, amount_currency:, metadata: nil)
        amount = OpenStruct.new(value: amount_value, currency: amount_currency)
        OpenStruct.new(
          id:          id,
          status:      status,
          customer_id: customer_id,
          interval:    interval,
          amount:      amount,
          metadata:    metadata
        )
      end
  end
end
