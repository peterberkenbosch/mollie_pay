require "test_helper"

module MolliePay
  class ProcessWebhookJobTest < ActiveJob::TestCase
    test "processes payment webhook" do
      customer = mollie_pay_customers(:acme)

      webmock_mollie_payment_get("tr_newpayment", status: "paid", customer_id: customer.mollie_id) do
        ProcessWebhookJob.perform_now("tr_newpayment")
      end

      assert MolliePay::Payment.find_by(mollie_id: "tr_newpayment")
    end

    # === Billink (manual capture) lifecycle ===

    test "billink webhook moves an open payment to authorized once and fires the hook once" do
      payment = mollie_pay_payments(:acme_oneoff)

      with_organization_hook(:on_mollie_payment_authorized) do |calls|
        2.times do
          deliver_billink_webhook(payment, status: "authorized")
        end

        assert_equal 1, calls.size
      end

      payment.reload
      assert_equal "authorized", payment.status
      assert_not_nil payment.authorized_at
    end

    test "billink webhook keeps authorized_at unchanged on a repeated authorized webhook" do
      payment = mollie_pay_payments(:acme_oneoff)

      deliver_billink_webhook(payment, status: "authorized")
      first_authorized_at = payment.reload.authorized_at

      travel 1.hour do
        deliver_billink_webhook(payment, status: "authorized")
      end

      assert_equal first_authorized_at, payment.reload.authorized_at
    end

    test "billink webhook moves an authorized payment to paid after capture and fires the paid hook once" do
      payment = mollie_pay_payments(:acme_authorized)

      with_organization_hook(:on_mollie_payment_paid) do |calls|
        deliver_billink_webhook(payment, status: "paid")

        assert_equal 1, calls.size
        assert_equal payment, calls.first
      end

      payment.reload
      assert_equal "paid", payment.status
      assert_not_nil payment.paid_at
      assert_not_nil payment.authorized_at
    end

    test "billink webhook moves an authorized payment to canceled after release and fires the canceled hook" do
      payment = mollie_pay_payments(:acme_authorized)

      with_organization_hook(:on_mollie_payment_canceled) do |calls|
        deliver_billink_webhook(payment, status: "canceled")

        assert_equal 1, calls.size
      end

      payment.reload
      assert_equal "canceled", payment.status
      assert_not_nil payment.canceled_at
    end

    test "billink webhook moves an authorized payment to expired and fires the expired hook" do
      payment = mollie_pay_payments(:acme_authorized)

      with_organization_hook(:on_mollie_payment_expired) do |calls|
        deliver_billink_webhook(payment, status: "expired")

        assert_equal 1, calls.size
      end

      payment.reload
      assert_equal "expired", payment.status
      assert_not_nil payment.expired_at
    end

    test "processes subscription webhook through the customer subscriptions endpoint" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = subscription.customer.mollie_id
      stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}")
        .to_return(status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "canceled"),
                   headers: { "Content-Type" => "application/hal+json" })

      ProcessWebhookJob.perform_now(subscription.mollie_id)

      assert_equal "canceled", subscription.reload.status
    end

    test "processes refund webhook through the payment refunds endpoint" do
      refund = mollie_pay_refunds(:acme_refund)
      stub_mollie_refund_get(refund, status: "refunded")

      ProcessWebhookJob.perform_now(refund.mollie_id)

      assert_equal "refunded", refund.reload.status
    end

    test "processes a canceled refund webhook without raising" do
      refund = mollie_pay_refunds(:acme_refund)
      stub_mollie_refund_get(refund, status: "canceled")

      ProcessWebhookJob.perform_now(refund.mollie_id)

      assert_equal "canceled", refund.reload.status
    end

    test "processes settlement webhook via ActiveSupport::Notifications" do
      settlement = OpenStruct.new(
        id: "stl_test123", status: "paidout",
        amount: OpenStruct.new(value: "100.00", currency: "EUR")
      )

      received = nil
      ActiveSupport::Notifications.subscribe("mollie_pay.settlement_received") do |*, payload|
        received = payload[:settlement]
      end

      Mollie::Settlement.stub(:get, settlement) do
        ProcessWebhookJob.perform_now("stl_test123")
      end

      assert_equal "stl_test123", received.id
      assert_equal "paidout", received.status
    ensure
      ActiveSupport::Notifications.unsubscribe("mollie_pay.settlement_received")
    end

    test "logs unknown webhook prefix" do
      assert_nothing_raised do
        ProcessWebhookJob.perform_now("ord_unknown123")
      end
    end

    test "retries on failure" do
      Mollie::Payment.stub(:get, ->(_) { raise StandardError, "Mollie down" }) do
        assert_enqueued_with(job: ProcessWebhookJob) do
          ProcessWebhookJob.perform_now("tr_test123")
        end
      end
    end

    test "discards when Mollie resource not found" do
      Mollie::Payment.stub(:get, ->(_) { raise Mollie::ResourceNotFoundError.new({}) }) do
        assert_nothing_raised do
          ProcessWebhookJob.perform_now("tr_nonexistent")
        end
      end
    end

    test "discards when local subscription not found" do
      assert_nothing_raised do
        ProcessWebhookJob.perform_now("sub_nonexistent")
      end
    end

    test "discards when local refund not found" do
      assert_nothing_raised do
        ProcessWebhookJob.perform_now("re_nonexistent")
      end
    end

    # Pay by Bank settles asynchronously: the first payment sits in "pending"
    # until the funds arrive, and only then does Mollie's directdebit mandate
    # become usable.
    test "pending paybybank first payment records no mandate and fires no hooks" do
      payment = create_paybybank_first_payment("tr_pbbpending")
      hooks = record_billable_hooks

      assert_no_difference -> { Mandate.count } do
        webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "pending")) do
          ProcessWebhookJob.perform_now(payment.mollie_id)
        end
      end

      assert_equal "pending", payment.reload.status
      assert_nil payment.paid_at
      assert_empty hooks
    ensure
      restore_billable_hooks
    end

    test "paid paybybank first payment records directdebit mandate and fires hooks once" do
      payment = create_paybybank_first_payment("tr_pbbpaid")
      customer = payment.customer
      hooks = record_billable_hooks

      webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "pending")) do
        ProcessWebhookJob.perform_now(payment.mollie_id)
      end

      # Mollie may deliver the paid webhook more than once.
      2.times do
        webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "paid", mandate_id: "mdt_pbb123")) do
          stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_pbb123")
            .to_return(status: 200, body: directdebit_mandate_json("mdt_pbb123", customer), headers: { "Content-Type" => "application/hal+json" })

          perform_enqueued_jobs { ProcessWebhookJob.perform_now(payment.mollie_id) }
        end
      end

      mandate = Mandate.find_by!(mollie_id: "mdt_pbb123")
      assert_equal "paid", payment.reload.status
      assert_not_nil payment.paid_at
      assert_equal "directdebit", mandate.method
      assert_equal "valid", mandate.status
      assert_not_nil mandate.mandated_at
      assert_equal [ [ :mandate_created, "mdt_pbb123" ], [ :first_payment_paid, "tr_pbbpaid" ] ], hooks
      assert_no_enqueued_jobs only: RefreshPendingMandateJob
    ensure
      restore_billable_hooks
    end

    test "mandate still pending when first payment is paid becomes valid on a later webhook" do
      payment = create_paybybank_first_payment("tr_pbblate")
      customer = payment.customer
      hooks = record_billable_hooks

      # Mollie may deliver the paid webhook more than once while the mandate is pending.
      %w[ pending pending valid ].each do |mandate_status|
        webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "paid", mandate_id: "mdt_pbblate")) do
          stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_pbblate")
            .to_return(status: 200, body: directdebit_mandate_json("mdt_pbblate", customer, status: mandate_status), headers: { "Content-Type" => "application/hal+json" })

          perform_enqueued_jobs(only: NotifyBillableJob) { ProcessWebhookJob.perform_now(payment.mollie_id) }
        end

        assert_equal mandate_status, Mandate.find_by!(mollie_id: "mdt_pbblate").status
      end

      assert_not_nil Mandate.find_by!(mollie_id: "mdt_pbblate").mandated_at
      assert_equal [ [ :first_payment_paid, "tr_pbblate" ], [ :mandate_created, "mdt_pbblate" ] ], hooks
      # Each delivery that still finds the mandate pending enqueues a refresh,
      # so a lost enqueue is recovered by the next delivery or webhook retry.
      assert_enqueued_jobs 2, only: RefreshPendingMandateJob
    ensure
      restore_billable_hooks
    end

    test "a hook that raised is called again when it is retried" do
      payment = mollie_pay_payments(:acme_oneoff)
      calls = 0
      Organization.define_method(:on_mollie_payment_paid) do |_payment|
        calls += 1
        raise "Mollie unavailable" if calls == 1
      end

      webmock_mollie_payment_get(payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id) do
        perform_enqueued_jobs { ProcessWebhookJob.perform_now(payment.mollie_id) }
      end

      assert_equal "paid", payment.reload.status
      assert_equal 2, calls
    ensure
      Organization.remove_method(:on_mollie_payment_paid)
    end

    # iDEAL can report the first payment paid while the mandate is still
    # pending, and Mollie sends no later webhook for either of them.
    test "mandate pending when an ideal first payment is paid is re-fetched until it is valid" do
      payment = create_paybybank_first_payment("tr_idealpending")
      customer = payment.customer
      hooks = record_billable_hooks
      mandate_url = "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_idealpending"

      webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, method: "ideal", status: "paid", mandate_id: "mdt_idealpending")) do
        stub_request(:get, mandate_url)
          .to_return(status: 200, body: directdebit_mandate_json("mdt_idealpending", customer, status: "pending"), headers: { "Content-Type" => "application/hal+json" })

        ProcessWebhookJob.perform_now(payment.mollie_id)
      end

      assert_equal "pending", Mandate.find_by!(mollie_id: "mdt_idealpending").status

      stub_request(:get, mandate_url)
        .to_return(status: 200, body: directdebit_mandate_json("mdt_idealpending", customer, status: "valid"), headers: { "Content-Type" => "application/hal+json" })
      perform_enqueued_jobs
      # The refresh enqueued the created hook during that flush.
      perform_enqueued_jobs only: NotifyBillableJob

      mandate = Mandate.find_by!(mollie_id: "mdt_idealpending")
      assert_equal "valid", mandate.status
      assert_not_nil mandate.mandated_at
      assert_equal [ [ :first_payment_paid, "tr_idealpending" ], [ :mandate_created, "mdt_idealpending" ] ], hooks
    ensure
      WebMock.reset!
      restore_billable_hooks
    end

    test "a webhook retry enqueues the mandate refresh when the first enqueue failed" do
      payment = create_paybybank_first_payment("tr_idealqueue")
      customer = payment.customer

      2.times do |delivery|
        webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, method: "ideal", status: "paid", mandate_id: "mdt_idealqueue")) do
          stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_idealqueue")
            .to_return(status: 200, body: directdebit_mandate_json("mdt_idealqueue", customer, status: "pending"), headers: { "Content-Type" => "application/hal+json" })

          if delivery.zero?
            RefreshPendingMandateJob.stub(:perform_later, ->(*) { raise "queue unavailable" }) do
              ProcessWebhookJob.perform_now(payment.mollie_id)
            end
          else
            ProcessWebhookJob.perform_now(payment.mollie_id)
          end
        end
      end

      assert_equal "pending", Mandate.find_by!(mollie_id: "mdt_idealqueue").status
      assert_enqueued_jobs 1, only: RefreshPendingMandateJob
    end

    test "paid first payment webhook exposes payment.mandate and mandate.payments inside hooks" do
      payment = create_paybybank_first_payment("tr_hook_mandate_valid")
      customer = payment.customer
      observed = []

      Organization.define_method(:on_mollie_mandate_created) do |mandate|
        observed << [ :mandate_created, mandate.mollie_id, mandate.payments.pluck(:id) ]
      end
      Organization.define_method(:on_mollie_first_payment_paid) do |paid_payment|
        observed << [ :first_payment_paid, paid_payment.mollie_id, paid_payment.mandate&.mollie_id ]
      end

      webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "paid", mandate_id: "mdt_hook_valid")) do
        stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_hook_valid")
          .to_return(status: 200, body: directdebit_mandate_json("mdt_hook_valid", customer, status: "valid"), headers: { "Content-Type" => "application/hal+json" })

        perform_enqueued_jobs(only: NotifyBillableJob) { ProcessWebhookJob.perform_now(payment.mollie_id) }
      end

      assert_equal [
        [ :mandate_created, "mdt_hook_valid", [ payment.id ] ],
        [ :first_payment_paid, "tr_hook_mandate_valid", "mdt_hook_valid" ]
      ], observed
    ensure
      restore_billable_hooks
    end

    test "pending mandate first payment webhook links payment before first_payment_paid and keeps link through refresh" do
      payment = create_paybybank_first_payment("tr_hook_mandate_pending")
      customer = payment.customer
      mandate_url = "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_hook_pending"
      observed = []

      Organization.define_method(:on_mollie_first_payment_paid) do |paid_payment|
        observed << [ :first_payment_paid, paid_payment.mandate&.mollie_id, paid_payment.mandate&.status ]
      end
      Organization.define_method(:on_mollie_mandate_created) do |mandate|
        observed << [ :mandate_created, mandate.mollie_id, mandate.status, mandate.payments.pluck(:id) ]
      end

      webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, method: "ideal", status: "paid", mandate_id: "mdt_hook_pending")) do
        stub_request(:get, mandate_url)
          .to_return(status: 200, body: directdebit_mandate_json("mdt_hook_pending", customer, status: "pending"), headers: { "Content-Type" => "application/hal+json" })

        perform_enqueued_jobs(only: NotifyBillableJob) { ProcessWebhookJob.perform_now(payment.mollie_id) }
      end

      assert_equal [ [ :first_payment_paid, "mdt_hook_pending", "pending" ] ], observed

      stub_request(:get, mandate_url)
        .to_return(status: 200, body: directdebit_mandate_json("mdt_hook_pending", customer, status: "valid"), headers: { "Content-Type" => "application/hal+json" })
      perform_enqueued_jobs
      perform_enqueued_jobs(only: NotifyBillableJob)

      assert_equal [
        [ :first_payment_paid, "mdt_hook_pending", "pending" ],
        [ :mandate_created, "mdt_hook_pending", "valid", [ payment.id ] ]
      ], observed
    ensure
      WebMock.reset!
      restore_billable_hooks
    end

    test "fast paid first-payment webhook racing with mollie_pay_first preserves both checkout_url and mandate_id" do
      org = organizations(:acme)
      customer = org.mollie_customer
      checkout_url = "https://www.mollie.com/checkout/fast-first"

      Mollie::Payment.stub(:create, lambda { |**params|
        webmock_mollie_payment_get("tr_fast_first_race",
          sequence_type: "first", status: "paid", customer_id: customer.mollie_id,
          mandate_id: "mdt_fast_first_race", redirect_url: params[:redirectUrl]) do
          stub_request(:get, "#{MOLLIE_API_BASE}/customers/#{customer.mollie_id}/mandates/mdt_fast_first_race")
            .to_return(status: 200, body: directdebit_mandate_json("mdt_fast_first_race", customer, status: "valid"), headers: { "Content-Type" => "application/hal+json" })

          ProcessWebhookJob.perform_now("tr_fast_first_race")
        end

        fake_mollie_payment(id: "tr_fast_first_race", status: "open", checkout_url: checkout_url)
      }) do
        payment = org.mollie_pay_first(
          amount: BigDecimal("10.00"),
          description: "Fast first payment",
          redirect_url: "https://example.com/return"
        )

        mandate = Mandate.find_by!(mollie_id: "mdt_fast_first_race")
        assert_equal "paid", payment.reload.status
        assert_equal checkout_url, payment.checkout_url
        assert_equal mandate, payment.mandate
      end
    end

    test "webhook retry heals payment.mandate_id via coalesce when mandate already exists without replaying hooks" do
      payment = create_paybybank_first_payment("tr_heal_mandate_retry")
      customer = payment.customer
      mandate = Mandate.create!(customer: customer, mollie_id: "mdt_already_saved", status: "valid", method: "directdebit")
      payment.update!(status: "paid", paid_at: Time.current, mandate_id: nil)

      webmock_mollie_payment_get(payment.mollie_id, **paybybank_payment(payment, status: "paid", mandate_id: mandate.mollie_id)) do
        ProcessWebhookJob.perform_now(payment.mollie_id)
      end

      assert_equal mandate, payment.reload.mandate
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    # === Out-of-order and concurrent webhook interleavings ===

    test "stale open payment response saved after paid makes no re-fetch and keeps paid outside a transaction" do
      payment = mollie_pay_payments(:acme_oneoff)
      outer_transactions = Payment.connection.open_transactions
      transactions_during_get = nil
      get_calls = 0

      # Simulate Job A fetching "open" while Job B saves "paid" before Job A finishes.
      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}").to_return do
        get_calls += 1
        transactions_during_get = Payment.connection.open_transactions
        paid_response = parse_mollie_object(Mollie::Payment, mollie_fixture("payment", id: payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id))
        Payment.record_from_mollie(paid_response, expected_version: 0)
        { status: 200, body: mollie_fixture("payment", id: payment.mollie_id, status: "open", customer_id: payment.customer.mollie_id),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      with_organization_hook(:on_mollie_payment_paid) do |calls|
        perform_enqueued_jobs(only: NotifyBillableJob) { ProcessWebhookJob.perform_now(payment.mollie_id) }

        assert_equal 1, calls.size
      end

      assert_equal 1, get_calls
      assert_equal outer_transactions, transactions_during_get
      assert_equal "paid", payment.reload.status
      assert_not_nil payment.paid_at
    end

    test "concurrent payment amount_refunded updates re-fetch and converge without regressing" do
      payment = mollie_pay_payments(:acme_first)
      get_calls = 0

      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}").to_return do
        get_calls += 1
        if get_calls == 1
          newer_json = JSON.parse(mollie_fixture("payment", id: payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id))
            .merge("amountRefunded" => { "currency" => "EUR", "value" => "5.00" }).to_json
          Payment.record_from_mollie(parse_mollie_object(Mollie::Payment, newer_json), expected_version: payment.sync_version)
          stale_json = JSON.parse(mollie_fixture("payment", id: payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id))
            .merge("amountRefunded" => { "currency" => "EUR", "value" => "0.00" }).to_json
          { status: 200, body: stale_json, headers: { "Content-Type" => "application/hal+json" } }
        else
          fresh_json = JSON.parse(mollie_fixture("payment", id: payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id))
            .merge("amountRefunded" => { "currency" => "EUR", "value" => "5.00" }).to_json
          { status: 200, body: fresh_json, headers: { "Content-Type" => "application/hal+json" } }
        end
      end

      ProcessWebhookJob.perform_now(payment.mollie_id)

      assert_equal 2, get_calls
      assert_equal BigDecimal("5.00"), payment.reload.amount_refunded
    end

    test "new payment webhook racing with concurrent insert re-fetches cleanly even under QueryCache" do
      customer = mollie_pay_customers(:acme)
      mollie_id = "tr_nil_race_cached"
      get_calls = 0

      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{mollie_id}").to_return do
        get_calls += 1
        if get_calls == 1
          Payment.create!(
            customer: customer, mollie_id: mollie_id, status: "open",
            amount: BigDecimal("10.00"), currency: "EUR", sequence_type: "oneoff"
          )
        end
        { status: 200, body: mollie_fixture("payment", id: mollie_id, status: "paid", customer_id: customer.mollie_id),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      ActiveRecord::Base.cache do
        ProcessWebhookJob.perform_now(mollie_id)
      end

      payment = Payment.find_by!(mollie_id: mollie_id)
      assert_equal 2, get_calls
      assert_equal "paid", payment.status
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_payment_paid, payment ]
    end

    test "identical concurrent paid webhooks short-circuit without re-fetching" do
      payment = mollie_pay_payments(:acme_first)
      get_calls = 0

      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}").to_return do
        get_calls += 1
        # Another worker completes an identical paid sync while our GET is in flight.
        Payment.where(id: payment.id).update_all("sync_version = sync_version + 1")
        { status: 200, body: mollie_fixture("payment", id: payment.mollie_id, status: "paid", customer_id: payment.customer.mollie_id, sequence_type: "first"),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      ProcessWebhookJob.perform_now(payment.mollie_id)

      assert_equal 1, get_calls
      assert_equal "paid", payment.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "stale active subscription response after suspension re-fetches via customer endpoint and stays suspended" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = subscription.customer.mollie_id
      url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}"
      call_count = 0

      stub_request(:get, url).to_return do
        call_count += 1
        if call_count == 1
          # Concurrent worker suspends the subscription while our GET is in flight.
          suspended_ms = parse_mollie_object(
            Mollie::Customer::Subscription,
            mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "suspended")
          )
          Subscription.record_from_mollie(suspended_ms, expected_version: subscription.sync_version)
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "active"),
            headers: { "Content-Type" => "application/hal+json" } }
        else
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "suspended"),
            headers: { "Content-Type" => "application/hal+json" } }
        end
      end

      ProcessWebhookJob.perform_now(subscription.mollie_id)

      assert_equal 2, call_count
      assert_equal "suspended", subscription.reload.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
    end

    test "subscription webhook overlapping with mollie_swap_subscription re-fetches swapped amount" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      subscription.update!(status: "pending")
      customer_id = subscription.customer.mollie_id
      url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}"
      call_count = 0

      stub_request(:get, url).to_return do
        call_count += 1
        if call_count == 1
          subscription.record_swap!(amount: BigDecimal("49.99"), interval: "1 year")
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "active", amount_value: "25.00", interval: "1 month"),
            headers: { "Content-Type" => "application/hal+json" } }
        else
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "active", amount_value: "49.99", interval: "1 year"),
            headers: { "Content-Type" => "application/hal+json" } }
        end
      end

      ProcessWebhookJob.perform_now(subscription.mollie_id)

      assert_equal 2, call_count
      subscription.reload
      assert_equal "active", subscription.status
      assert_equal BigDecimal("49.99"), subscription.amount
      assert_equal "1 year", subscription.interval
    end

    test "subscription ABA active-suspended-active closes the no-op hole via version bump" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = subscription.customer.mollie_id
      url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}"
      call_count = 0

      stub_request(:get, url).to_return do
        call_count += 1
        if call_count == 1
          # Job B observes restored active state and bumps sync_version before Job A saves stale suspended.
          active_ms = parse_mollie_object(
            Mollie::Customer::Subscription,
            mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "active")
          )
          Subscription.record_from_mollie(active_ms, expected_version: subscription.sync_version)
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "suspended"),
            headers: { "Content-Type" => "application/hal+json" } }
        else
          { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "active"),
            headers: { "Content-Type" => "application/hal+json" } }
        end
      end

      ProcessWebhookJob.perform_now(subscription.mollie_id)

      assert_equal 2, call_count
      assert_equal "active", subscription.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "three consecutive StaleSyncErrors re-enqueue ProcessWebhookJob and cap at 2 job attempts" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = subscription.customer.mollie_id
      url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}"
      call_count = 0

      stub_request(:get, url).to_return do
        call_count += 1
        Subscription.where(id: subscription.id).update_all("sync_version = sync_version + 1")
        { status: 200, body: mollie_fixture("subscription", id: subscription.mollie_id, customer_id: customer_id, status: "suspended"),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      perform_enqueued_jobs(only: ProcessWebhookJob) do
        assert_raises(MolliePay::StaleSyncError) do
          ProcessWebhookJob.perform_later(subscription.mollie_id)
        end
      end

      assert_equal 6, call_count
      assert_equal "active", subscription.reload.status
    end

    test "mid-flight deletion of payment during HTTP GET discards without resurrecting" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_id = payment.mollie_id
      customer_mollie_id = payment.customer.mollie_id
      get_calls = 0

      stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{mollie_id}").to_return do
        get_calls += 1
        payment.destroy!
        { status: 200, body: mollie_fixture("payment", id: mollie_id, status: "paid", customer_id: customer_mollie_id),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      assert_nothing_raised { ProcessWebhookJob.perform_now(mollie_id) }

      assert_equal 1, get_calls
      assert_not Payment.exists?(mollie_id: mollie_id)
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "mid-flight deletion of subscription during HTTP GET discards without resurrecting" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      mollie_id = subscription.mollie_id
      customer_id = subscription.customer.mollie_id
      url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{mollie_id}"

      stub_request(:get, url).to_return do
        subscription.destroy!
        { status: 200, body: mollie_fixture("subscription", id: mollie_id, customer_id: customer_id, status: "canceled"),
          headers: { "Content-Type" => "application/hal+json" } }
      end

      assert_nothing_raised { ProcessWebhookJob.perform_now(mollie_id) }

      assert_not Subscription.exists?(mollie_id: mollie_id)
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "delayed recurring payment webhook persists Mollie createdAt in created_at_mollie" do
      customer = mollie_pay_customers(:acme)
      subscription = mollie_pay_subscriptions(:acme_monthly)
      mollie_created_at = "2026-01-15T06:00:00+00:00"

      webmock_mollie_payment_get(
        "tr_delayed_recurring",
        status: "paid",
        customer_id: customer.mollie_id,
        sequence_type: "recurring",
        subscription_id: subscription.mollie_id,
        created_at: mollie_created_at
      ) do
        ProcessWebhookJob.perform_now("tr_delayed_recurring")
      end

      payment = Payment.find_by!(mollie_id: "tr_delayed_recurring")
      assert_equal Time.utc(2026, 1, 15, 6, 0, 0), payment.created_at_mollie
      assert_operator payment.created_at_mollie, :<, payment.created_at
      assert_equal subscription, payment.subscription
    end

    private

      def parse_mollie_object(klass, json)
        klass.new(Mollie::Util.nested_underscore_keys(JSON.parse(json)))
      end

      def stub_mollie_refund_get(refund, status:)
        payment_id = refund.payment.mollie_id
        stub_request(:get, "#{MOLLIE_API_BASE}/payments/#{payment_id}/refunds/#{refund.mollie_id}")
          .to_return(status: 200, body: mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_id, status: status, amount_value: "75.00"),
                     headers: { "Content-Type" => "application/hal+json" })
      end

      def deliver_billink_webhook(payment, status:)
        webmock_mollie_payment_get(payment.mollie_id, fixture: "payment_billink", status: status, customer_id: payment.customer.mollie_id) do
          perform_enqueued_jobs { ProcessWebhookJob.perform_now(payment.mollie_id) }
        end
      end

      # Payment.record_from_mollie reloads the owner, so a singleton method on
      # a test-local instance is never reached. Define the hook on the class
      # for the duration of the block and collect the payments it received.
      def with_organization_hook(hook_name)
        calls = []
        Organization.define_method(hook_name) { |payment| calls << payment }
        yield calls
      ensure
        Organization.remove_method(hook_name)
      end

      BILLABLE_HOOKS = %i[ on_mollie_first_payment_paid on_mollie_payment_paid on_mollie_mandate_created ].freeze

      def create_paybybank_first_payment(mollie_id)
        Payment.create!(
          customer:      mollie_pay_customers(:acme),
          mollie_id:     mollie_id,
          status:        "open",
          amount:        BigDecimal("10.00"),
          currency:      "EUR",
          sequence_type: "first"
        )
      end

      def paybybank_payment(payment, **overrides)
        { method: "paybybank", sequence_type: "first", customer_id: payment.customer.mollie_id, **overrides }
      end

      # Shape follows the Get mandate example in Mollie's OpenAPI spec.
      def directdebit_mandate_json(mollie_id, customer, status: "valid")
        {
          resource:         "mandate",
          id:               mollie_id,
          mode:             "test",
          status:           status,
          method:           "directdebit",
          details:          { consumerName: "John Doe", consumerAccount: "NL55INGB0000000000", consumerBic: "INGBNL2A" },
          mandateReference: nil,
          signatureDate:    "2026-10-05",
          customerId:       customer.mollie_id,
          createdAt:        "2026-10-05T10:49:08+00:00"
        }.to_json
      end

      # The job loads its own owner instance, so hooks are observed on the class.
      def record_billable_hooks
        calls = []
        Organization.define_method(:on_mollie_first_payment_paid) { |payment| calls << [ :first_payment_paid, payment.mollie_id ] }
        Organization.define_method(:on_mollie_payment_paid)       { |payment| calls << [ :payment_paid, payment.mollie_id ] }
        Organization.define_method(:on_mollie_mandate_created)    { |mandate| calls << [ :mandate_created, mandate.mollie_id ] }
        calls
      end

      def restore_billable_hooks
        BILLABLE_HOOKS.each do |hook|
          Organization.remove_method(hook) if Organization.instance_methods(false).include?(hook)
        end
      end
  end
end
