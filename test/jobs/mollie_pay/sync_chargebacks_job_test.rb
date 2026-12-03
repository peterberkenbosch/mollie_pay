require "test_helper"

module MolliePay
  class SyncChargebacksJobTest < ActiveJob::TestCase
    test "syncs chargebacks from Mollie and enqueues on_mollie_chargeback_received" do
      customer = mollie_pay_customers(:acme)
      payment = mollie_pay_payments(:acme_oneoff)

      webmock_mollie_payment_get_with_chargebacks(payment.mollie_id, customer_id: customer.mollie_id) do
        SyncChargebacksJob.perform_now(payment)
      end

      chargeback = Chargeback.find_by!(mollie_id: "chb_ls7ahg")
      assert_equal payment, chargeback.payment
      assert_equal BigDecimal("10.00"), chargeback.amount
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_chargeback_received, chargeback ]
    end

    test "retries independently after transient chargeback API failure even when subscription sync already converged" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer = subscription.customer
      payment_payload = JSON.parse(
        mollie_fixture(
          "payment",
          id: "tr_chargeback_retry",
          status: "paid",
          customer_id: customer.mollie_id,
          sequence_type: "recurring",
          subscription_id: subscription.mollie_id,
          amount_value: "25.00",
          amount_charged_back: { value: "10.00", currency: "EUR" }
        )
      )

      stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/subscriptions/#{subscription.mollie_id}").to_return(
        status: 200,
        body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer.mollie_id, status: "canceled"),
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/subscriptions/#{subscription.mollie_id}/payments?limit=250").to_return(
        status: 200,
        body: { count: 1, _embedded: { payments: [ payment_payload ] }, _links: { next: nil } }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:get, "#{MOLLIE_API_BASE}/payments/tr_chargeback_retry").to_return(
        status: 200,
        body: mollie_fixture(
          "payment",
          id: "tr_chargeback_retry",
          status: "paid",
          customer_id: customer.mollie_id,
          sequence_type: "recurring",
          subscription_id: subscription.mollie_id,
          amount_value: "25.00",
          amount_charged_back: { value: "10.00", currency: "EUR" },
          _links: {
            "self" => { "href" => "#{MOLLIE_API_BASE}/payments/tr_chargeback_retry", "type" => "application/hal+json" },
            "chargebacks" => { "href" => "#{MOLLIE_API_BASE}/payments/tr_chargeback_retry/chargebacks", "type" => "application/hal+json" }
          }
        ),
        headers: { "Content-Type" => "application/hal+json" }
      )

      chargeback_attempts = 0
      stub_request(:get, "#{MOLLIE_API_BASE}/payments/tr_chargeback_retry/chargebacks").to_return do
        chargeback_attempts += 1
        if chargeback_attempts == 1
          {
            status: 500,
            body: { status: 500, title: "Internal Server Error", detail: "Temporary error." }.to_json,
            headers: { "Content-Type" => "application/hal+json" }
          }
        else
          {
            status: 200,
            body: {
              count: 1,
              _embedded: {
                chargebacks: [
                  {
                    resource: "chargeback",
                    id: "chb_retry_ok",
                    amount: { value: "10.00", currency: "EUR" },
                    createdAt: "2026-03-16T12:00:00+00:00",
                    reason: { code: "AM04", description: "Insufficient funds" },
                    paymentId: "tr_chargeback_retry"
                  }
                ]
              },
              _links: {}
            }.to_json,
            headers: { "Content-Type" => "application/hal+json" }
          }
        end
      end

      perform_enqueued_jobs(only: [ SyncSubscriptionJob, SyncChargebacksJob ]) do
        SyncSubscriptionJob.perform_later(subscription)
      end

      assert_equal "canceled", subscription.reload.status
      payment = Payment.find_by!(mollie_id: "tr_chargeback_retry")
      assert_equal BigDecimal("10.00"), payment.amount_charged_back
      assert_equal 2, chargeback_attempts

      chargeback = Chargeback.find_by!(mollie_id: "chb_retry_ok")
      assert_equal payment, chargeback.payment
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_chargeback_received, chargeback ]
    end

    test "discards cleanly on Mollie 404 and deleted local payments" do
      payment = mollie_pay_payments(:acme_oneoff)
      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}").to_return(
        status: 404,
        body: { status: 404, title: "Not Found", detail: "No payment exists." }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_nothing_raised do
          perform_enqueued_jobs do
            SyncChargebacksJob.perform_later(payment)
          end
        end
      end

      ephemeral = Payment.create!(
        customer: mollie_pay_customers(:acme),
        mollie_id: "tr_deleted_before_cb_sync",
        status: "paid",
        amount: BigDecimal("10.00"),
        currency: "EUR",
        sequence_type: "oneoff"
      )
      SyncChargebacksJob.perform_later(ephemeral)
      ephemeral.destroy!

      assert_nothing_raised do
        perform_enqueued_jobs
      end

      assert_nothing_raised do
        SyncChargebacksJob.perform_now(ephemeral)
      end
    end
  end
end
