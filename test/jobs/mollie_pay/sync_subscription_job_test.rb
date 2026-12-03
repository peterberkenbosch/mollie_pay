require "test_helper"

module MolliePay
  class SyncSubscriptionJobTest < ActiveJob::TestCase
    test "syncs status and missed payments end-to-end and runs billable hooks via NotifyBillableJob" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer
      failed_payment = JSON.parse(
        mollie_fixture(
          "payment",
          id: "tr_job_missed_failed",
          status: "failed",
          customer_id: customer.mollie_id,
          sequence_type: "recurring",
          subscription_id: subscription.mollie_id,
          amount_value: "25.00"
        )
      )

      stub_subscription_get(subscription, status: "canceled")
      stub_subscription_payments(subscription, payments: [ failed_payment ])

      with_organization_hook(:on_mollie_subscription_canceled) do |canceled_calls|
        with_organization_hook(:on_mollie_payment_failed) do |failed_calls|
          perform_enqueued_jobs do
            SyncSubscriptionJob.perform_later(subscription)
          end

          assert_equal [ subscription.id ], canceled_calls.map(&:id)
          assert_equal [ "tr_job_missed_failed" ], failed_calls.map(&:mollie_id)
        end
      end

      assert_equal "canceled", subscription.reload.status
      assert_not customer.owner.mollie_subscribed?
    end

    test "cancels subscription and fires hook on HTTP 404 without discarding ResourceNotFoundError" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer

      stub_request(:get, subscription_url(subscription)).to_return(
        status: 404,
        body: { status: 404, title: "Not Found", detail: "Subscription not found." }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      with_organization_hook(:on_mollie_subscription_canceled) do |canceled_calls|
        perform_enqueued_jobs do
          SyncSubscriptionJob.perform_later(subscription)
        end

        assert_equal [ subscription.id ], canceled_calls.map(&:id)
      end

      assert_equal "canceled", subscription.reload.status
      assert_not_nil subscription.canceled_at
    end

    test "reloads fresh sync_version inside with_stale_sync_retry when a concurrent swap runs mid-fetch" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer
      attempts = 0

      stub_request(:get, subscription_url(subscription)).to_return do
        attempts += 1
        if attempts == 1
          Subscription.find(subscription.id).record_swap!(amount: BigDecimal("49.00"), interval: "1 year")
          {
            status: 200,
            body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer.mollie_id, status: "active", amount_value: "25.00", interval: "1 month"),
            headers: { "Content-Type" => "application/hal+json" }
          }
        else
          {
            status: 200,
            body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer.mollie_id, status: "active", amount_value: "49.00", interval: "1 year"),
            headers: { "Content-Type" => "application/hal+json" }
          }
        end
      end
      stub_subscription_payments(subscription, payments: [])

      SyncSubscriptionJob.perform_now(subscription)

      assert_equal 2, attempts
      subscription.reload
      assert_equal BigDecimal("49.00"), subscription.amount
      assert_equal "1 year", subscription.interval
      assert_equal 2, subscription.sync_version
    end

    test "discards cleanly on pre-perform deletion and mid-flight deletion for both 200 and 404" do
      disappeared = Subscription.create!(
        customer: mollie_pay_customers(:acme),
        mollie_id: "sub_deleted_before_perform",
        status: "active",
        amount: BigDecimal("10.00"),
        currency: "EUR",
        interval: "1 month",
        name: "ephemeral"
      )
      SyncSubscriptionJob.perform_later(disappeared)
      disappeared.destroy!

      assert_nothing_raised do
        perform_enqueued_jobs
      end

      active = mollie_pay_subscriptions(:acme_monthly)
      stub_request(:get, subscription_url(active)).to_return do
        Subscription.find(active.id).destroy!
        {
          status: 200,
          body: mollie_fixture("subscription", id: active.mollie_id, customer_id: active.customer.mollie_id, status: "active"),
          headers: { "Content-Type" => "application/hal+json" }
        }
      end

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_nothing_raised { SyncSubscriptionJob.perform_now(active) }
      end
      assert_not Subscription.exists?(id: active.id)

      addon = mollie_pay_subscriptions(:acme_addon)
      stub_request(:get, subscription_url(addon)).to_return do
        Subscription.find(addon.id).destroy!
        {
          status: 404,
          body: { status: 404, title: "Not Found", detail: "Not found." }.to_json,
          headers: { "Content-Type" => "application/hal+json" }
        }
      end

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_nothing_raised { SyncSubscriptionJob.perform_now(addon) }
      end
      assert_not Subscription.exists?(id: addon.id)
    end

    test "retries on transient Mollie 500 error without canceling the subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer
      attempts = 0

      stub_request(:get, subscription_url(subscription)).to_return do
        attempts += 1
        if attempts == 1
          {
            status: 500,
            body: { status: 500, title: "Internal Server Error", detail: "Temporary error." }.to_json,
            headers: { "Content-Type" => "application/hal+json" }
          }
        else
          {
            status: 200,
            body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer.mollie_id, status: "active"),
            headers: { "Content-Type" => "application/hal+json" }
          }
        end
      end
      stub_subscription_payments(subscription, payments: [])

      assert_no_enqueued_jobs only: NotifyBillableJob do
        perform_enqueued_jobs do
          SyncSubscriptionJob.perform_later(subscription)
        end
      end

      assert_equal 2, attempts
      assert_equal "active", subscription.reload.status
      assert_nil subscription.canceled_at
    end

    test "can be enqueued directly for a suspended subscription" do
      customer = mollie_pay_customers(:acme)
      suspended = Subscription.create!(
        customer: customer,
        mollie_id: "sub_manual_suspended",
        status: "suspended",
        amount: BigDecimal("19.00"),
        currency: "EUR",
        interval: "1 month",
        name: "paused_plan"
      )

      stub_subscription_get(suspended, status: "canceled", amount_value: "19.00")
      stub_subscription_payments(suspended, payments: [])

      perform_enqueued_jobs only: SyncSubscriptionJob do
        SyncSubscriptionJob.perform_later(suspended)
      end

      assert_equal "canceled", suspended.reload.status
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_subscription_canceled, suspended ]
    end

    test "three consecutive StaleSyncErrors re-enqueue SyncSubscriptionJob and cap at 2 job attempts" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer
      call_count = 0

      stub_request(:get, subscription_url(subscription)).to_return do
        call_count += 1
        Subscription.where(id: subscription.id).update_all("sync_version = sync_version + 1")
        {
          status: 200,
          body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer.mollie_id, status: "suspended"),
          headers: { "Content-Type" => "application/hal+json" }
        }
      end
      stub_subscription_payments(subscription, payments: [])

      perform_enqueued_jobs(only: SyncSubscriptionJob) do
        assert_raises(MolliePay::StaleSyncError) do
          SyncSubscriptionJob.perform_later(subscription)
        end
      end

      assert_equal 6, call_count
      assert_equal "active", subscription.reload.status
    end

    private

      def subscription_url(subscription)
        "#{MOLLIE_API_BASE}/customers/#{subscription.customer.mollie_id}/subscriptions/#{subscription.mollie_id}"
      end

      def stub_subscription_get(subscription, **overrides)
        body = mollie_fixture("subscription", id: subscription.mollie_id, customer_id: subscription.customer.mollie_id, **overrides)
        stub_request(:get, subscription_url(subscription)).to_return(
          status: 200,
          body: body,
          headers: { "Content-Type" => "application/hal+json" }
        )
      end

      def stub_subscription_payments(subscription, payments:)
        url = "#{subscription_url(subscription)}/payments?limit=250"
        body = { count: payments.size, _embedded: { payments: payments }, _links: { next: nil } }.to_json
        stub_request(:get, url).to_return(
          status: 200,
          body: body,
          headers: { "Content-Type" => "application/hal+json" }
        )
      end

      def with_organization_hook(hook_name)
        calls = []
        Organization.define_method(hook_name) { |record| calls << record }
        yield calls
      ensure
        Organization.remove_method(hook_name)
      end
  end
end
