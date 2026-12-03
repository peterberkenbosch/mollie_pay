require "test_helper"

module MolliePay
  class SyncSubscriptionsJobTest < ActiveJob::TestCase
    test "enqueues SyncSubscriptionJob only for pending and active subscriptions on the sweep queue" do
      customer = mollie_pay_customers(:acme)
      active_monthly = mollie_pay_subscriptions(:acme_monthly)
      active_addon = mollie_pay_subscriptions(:acme_addon)

      pending_sub = Subscription.create!(
        customer: customer,
        mollie_id: "sub_sweep_pending",
        status: "pending",
        amount: BigDecimal("15.00"),
        currency: "EUR",
        interval: "1 month",
        name: "pending_plan"
      )
      Subscription.create!(
        customer: customer,
        mollie_id: "sub_sweep_suspended",
        status: "suspended",
        amount: BigDecimal("15.00"),
        currency: "EUR",
        interval: "1 month",
        name: "suspended_plan"
      )
      Subscription.create!(
        customer: customer,
        mollie_id: "sub_sweep_canceled",
        status: "canceled",
        canceled_at: Time.current,
        amount: BigDecimal("15.00"),
        currency: "EUR",
        interval: "1 month",
        name: "canceled_plan"
      )
      Subscription.create!(
        customer: customer,
        mollie_id: "sub_sweep_completed",
        status: "completed",
        amount: BigDecimal("15.00"),
        currency: "EUR",
        interval: "1 month",
        name: "completed_plan"
      )

      assert_enqueued_jobs 3, only: SyncSubscriptionJob do
        SyncSubscriptionsJob.perform_now
      end

      assert_enqueued_with job: SyncSubscriptionJob, args: [ active_monthly ], queue: "default"
      assert_enqueued_with job: SyncSubscriptionJob, args: [ active_addon ], queue: "default"
      assert_enqueued_with job: SyncSubscriptionJob, args: [ pending_sub ], queue: "default"
    end

    test "propagates custom queue_name from SyncSubscriptionsJob to fanned-out SyncSubscriptionJob instances" do
      active_monthly = mollie_pay_subscriptions(:acme_monthly)
      active_addon = mollie_pay_subscriptions(:acme_addon)

      perform_enqueued_jobs only: SyncSubscriptionsJob do
        SyncSubscriptionsJob.set(queue: :low).perform_later
      end

      assert_enqueued_jobs 2, only: SyncSubscriptionJob
      assert_enqueued_with job: SyncSubscriptionJob, args: [ active_monthly ], queue: "low"
      assert_enqueued_with job: SyncSubscriptionJob, args: [ active_addon ], queue: "low"
    end
  end
end
