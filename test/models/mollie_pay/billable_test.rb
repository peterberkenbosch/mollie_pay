require "test_helper"

module MolliePay
  class BillableTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    EXISTING_PAYMENT_CREATE_KEYS = %i[ amount description redirectUrl webhookUrl customerId sequenceType method metadata idempotency_key ].sort.freeze

    setup do
      @org = organizations(:acme)
    end

    test "mollie_subscribed? returns true when active subscription exists" do
      assert @org.mollie_subscribed?
    end

    test "mollie_subscribed? returns false without customer" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_not org.mollie_subscribed?
    end

    test "mollie_mandated? returns true when valid mandate exists" do
      assert @org.mollie_mandated?
    end

    test "mollie_mandated? returns false without customer" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_not org.mollie_mandated?
    end

    test "mollie_subscription returns active subscription" do
      assert_equal mollie_pay_subscriptions(:acme_monthly), @org.mollie_subscription
    end

    test "mollie_mandate returns valid mandate" do
      assert_equal mollie_pay_mandates(:acme_mandate), @org.mollie_mandate
    end

    test "mollie_payments returns payments relation" do
      assert_includes @org.mollie_payments, mollie_pay_payments(:acme_first)
    end

    test "mollie_payments returns empty relation without customer" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_equal Payment.none.to_a, org.mollie_payments.to_a
    end

    test "mollie_pay_once creates a one-off payment with checkout_url" do
      stub_mollie_payment_create(id: "tr_oneoff_new") do
        payment = @org.mollie_pay_once(
          amount: BigDecimal("50.00"),
          description: "One-off charge",
          redirect_url: "https://example.com/return"
        )

        assert_equal "tr_oneoff_new", payment.mollie_id
        assert_equal "open", payment.status
        assert_equal BigDecimal("50.00"), payment.amount
        assert_equal "oneoff", payment.sequence_type
        assert_equal @org.mollie_customer, payment.customer
        assert payment.checkout_url.present?
      end
    end

    test "mollie_pay_first creates a first payment with checkout_url" do
      stub_mollie_payment_create(id: "tr_first_new") do
        payment = @org.mollie_pay_first(
          amount: BigDecimal("10.00"),
          description: "Setup fee",
          redirect_url: "https://example.com/return"
        )

        assert_equal "tr_first_new", payment.mollie_id
        assert_equal "open", payment.status
        assert_equal BigDecimal("10.00"), payment.amount
        assert_equal "first", payment.sequence_type
        assert payment.checkout_url.present?
      end
    end

    test "mollie_pay_once uses default_redirect_path with :id interpolation when no redirect_url given" do
      MolliePay.configuration.default_redirect_path = "/payments/:id"

      passed_redirect_url = nil
      response = fake_mollie_payment(id: "tr_default_redir")
      fake_create = ->(**args) { passed_redirect_url = args[:redirectUrl]; response }

      Mollie::Payment.stub(:create, fake_create) do
        payment = @org.mollie_pay_once(amount: BigDecimal("30.00"), description: "Default redirect")

        assert_equal "tr_default_redir", payment.mollie_id
        assert payment.checkout_url.present?
        assert_equal "https://example.com/payments/#{payment.id}", passed_redirect_url
      end
    ensure
      MolliePay.configuration.default_redirect_path = nil
    end

    test "mollie_pay_once prefers per-call redirect_url over default" do
      MolliePay.configuration.default_redirect_path = "/payments/:id"

      passed_redirect_url = nil
      response = fake_mollie_payment(id: "tr_override")
      fake_create = ->(**args) { passed_redirect_url = args[:redirectUrl]; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("20.00"),
          description: "Override redirect",
          redirect_url: "https://example.com/custom-return"
        )
      end

      assert_equal "https://example.com/custom-return", passed_redirect_url
    ensure
      MolliePay.configuration.default_redirect_path = nil
    end

    test "mollie_pay_once passes method to Mollie API when provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_method_once")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("30.00"),
          description: "iDEAL payment",
          redirect_url: "https://example.com/return",
          method: "ideal"
        )
      end

      assert_equal "ideal", received_args[:method]
    end

    test "mollie_pay_first passes method to Mollie API when provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_method_first")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(
          amount: BigDecimal("10.00"),
          description: "First iDEAL",
          redirect_url: "https://example.com/return",
          method: "ideal"
        )
      end

      assert_equal "ideal", received_args[:method]
      assert_equal "first", received_args[:sequenceType]
    end

    test "mollie_pay_first passes paybybank method to Mollie API" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_method_paybybank")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(
          amount: BigDecimal("10.00"),
          description: "First Pay by Bank",
          redirect_url: "https://example.com/return",
          method: "paybybank"
        )
      end

      assert_equal "paybybank", received_args[:method]
      assert_equal "first", received_args[:sequenceType]
    end

    test "mollie_pay_once passes nil method when not provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_no_method")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("30.00"),
          description: "No method specified",
          redirect_url: "https://example.com/return"
        )
      end

      assert_nil received_args[:method]
    end

    test "mollie_pay_once passes metadata to Mollie API when provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_meta_once")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("30.00"),
          description: "With metadata",
          redirect_url: "https://example.com/return",
          metadata: { plan: "yearly", source: "checkout" }
        )
      end

      assert_equal({ plan: "yearly", source: "checkout" }, received_args[:metadata])
    end

    test "mollie_pay_first passes metadata to Mollie API when provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_meta_first")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(
          amount: BigDecimal("10.00"),
          description: "First with metadata",
          redirect_url: "https://example.com/return",
          metadata: { plan: "monthly" }
        )
      end

      assert_equal({ plan: "monthly" }, received_args[:metadata])
      assert_equal "first", received_args[:sequenceType]
    end

    test "mollie_pay_once passes nil metadata when not provided" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_no_meta")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("30.00"),
          description: "No metadata",
          redirect_url: "https://example.com/return"
        )
      end

      assert_nil received_args[:metadata]
    end

    test "mollie_pay_once raises when no redirect_url and no default configured" do
      MolliePay.configuration.default_redirect_path = nil

      assert_raises(MolliePay::ConfigurationError) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "No redirect")
      end
    end

    test "mollie_pay_once raises when redirect_url is blank string" do
      MolliePay.configuration.default_redirect_path = nil

      assert_raises(MolliePay::ConfigurationError) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Blank redirect", redirect_url: "")
      end
    end

    # On SQLite an open transaction holds the database's only write lock, so
    # every other write in the app would wait for Mollie's answer.
    test "mollie_pay_once calls Mollie outside a database transaction" do
      outer_transactions = Payment.connection.open_transactions
      transactions_during_call = nil
      response = fake_mollie_payment(id: "tr_no_txn")
      fake_create = ->(**) { transactions_during_call = Payment.connection.open_transactions; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Test", redirect_url: "https://example.com/return")
      end

      assert_equal outer_transactions, transactions_during_call
      assert_equal "tr_no_txn", Payment.find_by!(mollie_id: "tr_no_txn").mollie_id
    end

    test "mollie_pay_once recovers when an ultra-fast webhook inserts the paid payment before save" do
      customer = mollie_pay_customers(:acme)
      response = fake_mollie_payment(id: "tr_ultrafast", status: "open", checkout_url: "https://mollie.com/checkout/fast")

      fake_create = ->(**) do
        Payment.create!(
          customer: customer, mollie_id: "tr_ultrafast", status: "paid",
          paid_at: Time.current, amount: BigDecimal("10.00"), currency: "EUR", sequence_type: "oneoff"
        )
        response
      end

      payment = Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Fast", redirect_url: "https://example.com/return")
      end

      assert_equal "tr_ultrafast", payment.mollie_id
      assert_equal "paid", payment.status
      assert_equal "https://mollie.com/checkout/fast", payment.checkout_url
      assert_equal 1, payment.sync_version
    end

    test "mollie_pay_once keeps default_redirect_path id when an ultra-fast webhook inserts the payment first" do
      customer = mollie_pay_customers(:acme)
      previous_redirect_path = MolliePay.configuration.default_redirect_path
      MolliePay.configuration.default_redirect_path = "/payments/:id"

      received_redirect_url = nil
      response = fake_mollie_payment(id: "tr_ultrafast_redirect", status: "open", checkout_url: "https://mollie.com/checkout/fast-redirect")

      fake_create = ->(**args) do
        received_redirect_url = args[:redirectUrl]
        webhook_mp = OpenStruct.new(
          id:                  "tr_ultrafast_redirect",
          status:              "paid",
          customer_id:         customer.mollie_id,
          sequence_type:       "oneoff",
          amount:              OpenStruct.new(value: "10.00", currency: "EUR"),
          redirect_url:        received_redirect_url,
          mandate_id:          nil,
          subscription_id:     nil,
          amount_refunded:     nil,
          amount_remaining:    nil,
          amount_captured:     nil,
          amount_charged_back: nil
        )
        Payment.record_from_mollie(webhook_mp)
        response
      end

      payment = Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Fast redirect")
      end

      assert_equal "https://example.com/payments/#{payment.id}", received_redirect_url
      assert_equal payment, Payment.find(payment.id)
      assert_equal "tr_ultrafast_redirect", payment.mollie_id
      assert_equal "paid", payment.status
      assert_equal "https://mollie.com/checkout/fast-redirect", payment.checkout_url
      assert_equal 1, payment.sync_version
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ @org, :on_mollie_payment_paid, payment ]
    ensure
      MolliePay.configuration.default_redirect_path = previous_redirect_path
    end

    test "mollie_pay_first allows a zero-amount payment and sends 0.00 to Mollie" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_first_zero")
      fake_create = ->(**args) { received_args = args; response }

      payment = Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(
          amount: BigDecimal("0"),
          description: "Card mandate",
          redirect_url: "https://example.com/return",
          method: "creditcard"
        )
      end

      assert_equal({ currency: "EUR", value: "0.00" }, received_args[:amount])
      assert_equal "first", received_args[:sequenceType]
      assert_equal "creditcard", received_args[:method]
      assert_equal "tr_first_zero", payment.mollie_id
      assert_equal BigDecimal("0"), payment.reload.amount
      assert_equal "first", payment.sequence_type
    end

    test "mollie_pay_once and mollie_pay_first store created_at_mollie when Mollie returns createdAt" do
      webmock_payment = webmock_mollie_payment_create(id: "tr_webmock_created_at") do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "WebMock", redirect_url: "https://example.com/return")
      end
      assert_equal Time.utc(2026, 3, 15, 12, 0, 0), webmock_payment.reload.created_at_mollie

      first_time = Time.utc(2026, 5, 10, 14, 20, 0)
      first_payment = stub_mollie_payment_create(id: "tr_first_created_at", created_at: first_time) do
        @org.mollie_pay_first(amount: BigDecimal("0"), description: "Setup", redirect_url: "https://example.com/return")
      end
      assert_equal first_time, first_payment.reload.created_at_mollie

      without_timestamp = stub_mollie_payment_create(id: "tr_no_created_at") do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "No timestamp", redirect_url: "https://example.com/return")
      end
      assert_nil without_timestamp.reload.created_at_mollie
    end

    test "mollie_pay_first rejects negative and nil amounts before calling Mollie" do
      never_called = ->(**) { flunk "Mollie::Payment.create should not be called" }

      [ BigDecimal("-0.01"), nil ].each do |invalid_amount|
        assert_no_difference -> { Payment.count } do
          Mollie::Payment.stub(:create, never_called) do
            assert_raises(ActiveRecord::RecordInvalid) do
              @org.mollie_pay_first(amount: invalid_amount, description: "Invalid", redirect_url: "https://example.com/return")
            end
          end
        end
      end
    end

    test "mollie_pay_once rejects an invalid amount before calling Mollie" do
      never_called = ->(**) { flunk "Mollie::Payment.create should not be called" }

      assert_no_difference -> { Payment.count } do
        Mollie::Payment.stub(:create, never_called) do
          assert_raises(ActiveRecord::RecordInvalid) do
            @org.mollie_pay_once(amount: BigDecimal("0"), description: "Test", redirect_url: "https://example.com/return")
          end
        end
      end
    end

    test "mollie_pay_once saves no payment when Mollie refuses it" do
      refuse = ->(**) { raise Mollie::RequestError, "Unprocessable Entity" }

      assert_no_difference -> { Payment.count } do
        Mollie::Payment.stub(:create, refuse) do
          assert_raises(Mollie::RequestError) do
            @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Test", redirect_url: "https://example.com/return")
          end
        end
      end
    end

    test "mollie_pay_once creates customer on mollie if none exists" do
      org = Organization.create!(name: "Fresh Org", email: "fresh@org.nl")
      assert_nil org.mollie_customer

      stub_mollie_customer_and_payment_create(
        customer_overrides: { id: "cst_fresh123" },
        payment_overrides:  { id: "tr_fresh_pay" }
      ) do
        payment = org.mollie_pay_once(
          amount: BigDecimal("25.00"),
          description: "First charge",
          redirect_url: "https://example.com/return"
        )

        assert_not_nil org.reload.mollie_customer
        assert_equal "cst_fresh123", org.mollie_customer.mollie_id
        assert_equal "tr_fresh_pay", payment.mollie_id
        assert payment.checkout_url.present?
      end
    end

    test "mollie_refund creates a full refund" do
      payment = mollie_pay_payments(:acme_oneoff)

      stub_mollie_refund_create(id: "re_full123") do
        refund = @org.mollie_refund(payment)

        assert_equal "re_full123", refund.mollie_id
        assert_equal "queued", refund.status
        assert_equal payment.amount, refund.amount
        assert_equal payment, refund.payment
      end
    end

    test "mollie_refund creates a partial refund" do
      payment = mollie_pay_payments(:acme_oneoff)

      stub_mollie_refund_create(id: "re_partial123") do
        refund = @org.mollie_refund(payment, amount: BigDecimal("25.00"))

        assert_equal "re_partial123", refund.mollie_id
        assert_equal BigDecimal("25.00"), refund.amount
      end
    end

    test "mollie_subscribe returns existing active subscription" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      assert_equal "active", existing.status

      result = @org.mollie_subscribe(
        amount: BigDecimal("50.00"),
        interval: "1 year",
        description: "Different plan"
      )

      assert_equal existing, result
    end

    test "mollie_subscribe returns existing pending subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      subscription.update!(status: "pending")

      result = @org.mollie_subscribe(
        amount: BigDecimal("25.00"),
        interval: "1 month",
        description: "Monthly plan"
      )

      assert_equal subscription, result
    end

    test "mollie_subscribe creates new when only canceled subscriptions exist" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      stub_mollie_subscription_create(id: "sub_after_cancel") do
        subscription = @org.mollie_subscribe(
          amount: BigDecimal("25.00"),
          interval: "1 month",
          description: "Re-subscribe"
        )

        assert_equal "sub_after_cancel", subscription.mollie_id
        assert_equal "active", subscription.status
      end
    end

    test "mollie_subscribe raises without mandate" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_raises(MolliePay::MandateRequired) do
        org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan")
      end
    end

    test "mollie_subscribe creates a subscription" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      stub_mollie_subscription_create(id: "sub_new123") do
        subscription = @org.mollie_subscribe(
          amount: BigDecimal("25.00"),
          interval: "1 month",
          description: "Monthly plan"
        )

        assert_equal "sub_new123", subscription.mollie_id
        assert_equal "active", subscription.status
        assert_equal BigDecimal("25.00"), subscription.amount
        assert_equal "1 month", subscription.interval
      end
    end

    test "mollie_subscribe calls Mollie::Customer::Subscription.create with customer_id" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      received_args = nil
      response = fake_mollie_subscription(id: "sub_api_class_test")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Customer::Subscription.stub(:create, fake_create) do
        @org.mollie_subscribe(
          amount: BigDecimal("25.00"),
          interval: "1 month",
          description: "API class test"
        )
      end

      assert_not_nil received_args, "Mollie::Customer::Subscription.create was not called"
      assert_equal @org.mollie_customer.mollie_id, received_args[:customer_id]
      assert_equal({ currency: "EUR", value: "25.00" }, received_args[:amount])
      assert_equal "1 month", received_args[:interval]
      assert_equal "API class test", received_args[:description]
    end

    test "mollie_subscribe does not call top-level Mollie::Subscription" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      called = false
      top_level_create = ->(**_args) { called = true; fake_mollie_subscription }

      # Stub the correct class to succeed
      response = fake_mollie_subscription(id: "sub_correct")
      Mollie::Customer::Subscription.stub(:create, response) do
        # Stub the wrong class to detect if it's called
        Mollie::Subscription.stub(:create, top_level_create) do
          @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Test")
        end
      end

      assert_not called, "Top-level Mollie::Subscription.create should not be called"
    end

    test "mollie_subscribe with mandate sends mandateId in JSON body for the chosen valid mandate" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      second_mandate = Mandate.create!(
        customer:  @org.mollie_customer,
        mollie_id: "mdt_second_valid",
        status:    "valid",
        method:    "directdebit"
      )
      second_mandate.mollie_id = "mdt_tampered_in_memory"

      captured_body = nil
      url = "#{MOLLIE_API_BASE}/customers/#{@org.mollie_customer.mollie_id}/subscriptions"
      stub_request(:post, url)
        .with { |req| captured_body = JSON.parse(req.body); true }
        .to_return(status: 201, body: mollie_fixture("subscription", id: "sub_pinned_mdt"), headers: { "Content-Type" => "application/hal+json" })

      subscription = @org.mollie_subscribe(
        amount: BigDecimal("25.00"),
        interval: "1 month",
        description: "Monthly on second mandate",
        mandate: second_mandate
      )

      assert_equal "sub_pinned_mdt", subscription.mollie_id
      assert_equal "mdt_second_valid", captured_body["mandateId"]
      assert_requested :post, url, times: 1
    ensure
      WebMock.reset!
    end

    test "mollie_subscribe without mandate omits mandateId from JSON body" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      captured_body = nil
      url = "#{MOLLIE_API_BASE}/customers/#{@org.mollie_customer.mollie_id}/subscriptions"
      stub_request(:post, url)
        .with { |req| captured_body = JSON.parse(req.body); true }
        .to_return(status: 201, body: mollie_fixture("subscription", id: "sub_unpinned_mdt"), headers: { "Content-Type" => "application/hal+json" })

      @org.mollie_subscribe(
        amount: BigDecimal("25.00"),
        interval: "1 month",
        description: "Monthly default mandate"
      )

      assert_not captured_body.key?("mandateId")
      assert_requested :post, url, times: 1
    ensure
      WebMock.reset!
    end

    test "mollie_subscribe rejects pending or invalid mandate even when another valid mandate exists" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      assert @org.mollie_mandated?

      pending_mandate = Mandate.create!(customer: @org.mollie_customer, mollie_id: "mdt_sub_pending", status: "pending", method: "directdebit")
      invalid_mandate = Mandate.create!(customer: @org.mollie_customer, mollie_id: "mdt_sub_invalid", status: "valid", method: "directdebit")
      Mandate.where(id: invalid_mandate.id).update_all(status: "invalid")

      api_called = false
      Mollie::Customer::Subscription.stub(:create, ->(**) { api_called = true; fake_mollie_subscription }) do
        [ pending_mandate, invalid_mandate ].each do |bad_mandate|
          error = assert_raises(MolliePay::MandateRequired) do
            @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan", mandate: bad_mandate)
          end
          assert_equal "Mandate is not valid", error.message
        end
      end

      assert_not api_called
    end

    test "mollie_subscribe rejects foreign, unsaved, or non-mandate arguments and owners without a customer" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      valid_mandate = mollie_pay_mandates(:acme_mandate)

      other_org = Organization.create!(name: "Foreign Mandate Org", email: "foreign-sub@org.nl")
      other_customer = Customer.create!(owner: other_org, mollie_id: "cst_foreign_sub")
      foreign_mandate = Mandate.create!(customer: other_customer, mollie_id: "mdt_foreign_sub", status: "valid", method: "directdebit")

      unsaved_blank = Mandate.new(customer: @org.mollie_customer, mollie_id: "mdt_unsaved_blank", status: "valid", method: "directdebit")
      unsaved_spoofed_id = Mandate.new(id: valid_mandate.id, customer: @org.mollie_customer, mollie_id: "mdt_spoofed", status: "valid", method: "directdebit")
      wrong_type = mollie_pay_payments(:acme_first)

      api_called = false
      Mollie::Customer::Subscription.stub(:create, ->(**) { api_called = true; fake_mollie_subscription }) do
        [ foreign_mandate, unsaved_blank, unsaved_spoofed_id, wrong_type, "mdt_raw_string" ].each do |bad_mandate|
          error = assert_raises(MolliePay::Error) do
            @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan", mandate: bad_mandate)
          end
          assert_equal "Mandate does not belong to this customer", error.message
        end

        no_customer_org = Organization.create!(name: "No Customer Org", email: "nocust-sub@org.nl")
        error = assert_raises(MolliePay::Error) do
          no_customer_org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan", mandate: valid_mandate)
        end
        assert_equal "Mandate does not belong to this customer", error.message
      end

      assert_not api_called
    end

    test "mollie_subscribe validates mandate before returning an existing active subscription" do
      existing = mollie_pay_subscriptions(:acme_monthly)
      assert existing.active?

      valid_second = Mandate.create!(customer: @org.mollie_customer, mollie_id: "mdt_existing_valid", status: "valid", method: "directdebit")
      pending_mandate = Mandate.create!(customer: @org.mollie_customer, mollie_id: "mdt_existing_pending", status: "pending", method: "directdebit")

      assert_raises(MolliePay::MandateRequired) do
        @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan", mandate: pending_mandate)
      end

      result = @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Plan", mandate: valid_second)
      assert_equal existing, result
    end

    test "mollie_cancel_subscription raises without active subscription" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_raises(MolliePay::SubscriptionNotFound) do
        org.mollie_cancel_subscription
      end
    end

    test "mollie_cancel_subscription cancels the subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      assert subscription.active?

      stub_mollie_subscription_cancel do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", subscription.reload.status
      assert_not_nil subscription.canceled_at
    end

    test "mollie_cancel_subscription returns the canceled subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      canceled = stub_mollie_subscription_cancel do
        @org.mollie_cancel_subscription
      end

      assert_equal subscription, canceled
      assert canceled.canceled?
    end

    test "mollie_cancel_subscription cancels a pending subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      subscription.update!(status: "pending")

      stub_mollie_subscription_cancel do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", subscription.reload.status
      assert_not_nil subscription.canceled_at
    end

    test "mollie_cancel_subscription marks a subscription Mollie no longer knows as canceled" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      with_mollie_subscription_delete(subscription, status: 404, title: "Not Found", detail: "No subscription exists with token #{subscription.mollie_id}.") do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", subscription.reload.status
      assert_not_nil subscription.canceled_at
    end

    test "mollie_cancel_subscription marks a subscription Mollie already cancelled as canceled" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      with_mollie_subscription_delete(subscription, status: 422, title: "Unprocessable Entity", detail: "The subscription has been cancelled") do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", subscription.reload.status
      assert_not_nil subscription.canceled_at
    end

    test "mollie_cancel_subscription raises other refusals and keeps the subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      with_mollie_subscription_delete(subscription, status: 422, title: "Unprocessable Entity", detail: "The customer could not be found") do
        assert_raises(Mollie::RequestError) { @org.mollie_cancel_subscription }
      end

      assert_equal "active", subscription.reload.status
      assert_nil subscription.canceled_at
    end

    test "mollie_cancel_subscription calls Mollie::Customer::Subscription.cancel" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      received_id = nil
      received_options = nil
      fake_cancel = ->(id, **opts) { received_id = id; received_options = opts; nil }

      Mollie::Customer::Subscription.stub(:cancel, fake_cancel) do
        @org.mollie_cancel_subscription
      end

      assert_equal subscription.mollie_id, received_id
      assert_equal @org.mollie_customer.mollie_id, received_options[:customer_id]
    end

    # === Mandate create & revoke ===

    test "mollie_create_mandate creates mandate on Mollie and persists locally" do
      stub_mollie_mandate_create(id: "mdt_new123") do
        mandate = @org.mollie_create_mandate(
          method: "directdebit",
          consumer_name: "Acme Corp",
          consumer_account: "NL55INGB0000000000"
        )

        assert_equal "mdt_new123", mandate.mollie_id
        assert_equal "valid", mandate.status
        assert_equal "directdebit", mandate.method
        assert_equal @org.mollie_customer, mandate.customer
        assert_not_nil mandate.mandated_at
      end
    end

    test "mollie_create_mandate creates customer if none exists" do
      org = Organization.create!(name: "Fresh Org", email: "fresh@org.nl")
      assert_nil org.mollie_customer

      customer_response = fake_mollie_customer(id: "cst_fresh_mdt")
      mandate_response  = fake_mollie_mandate(id: "mdt_fresh123")

      Mollie::Customer.stub(:create, customer_response) do
        Mollie::Customer::Mandate.stub(:create, mandate_response) do
          mandate = org.mollie_create_mandate(
            method: "directdebit",
            consumer_name: "Fresh Org",
            consumer_account: "NL55INGB0000000000"
          )

          assert_not_nil org.reload.mollie_customer
          assert_equal "cst_fresh_mdt", org.mollie_customer.mollie_id
          assert_equal "mdt_fresh123", mandate.mollie_id
        end
      end
    end

    test "mollie_create_mandate fires on_mollie_mandate_created for valid mandates" do
      stub_mollie_mandate_create(id: "mdt_hook123", status: "valid") do
        @org.mollie_create_mandate(
          method: "directdebit",
          consumer_name: "Acme Corp",
          consumer_account: "NL55INGB0000000000"
        )
      end

      mandate = Mandate.find_by!(mollie_id: "mdt_hook123")
      assert_enqueued_with job: NotifyBillableJob, args: [ @org, :on_mollie_mandate_created, mandate ]
    end

    test "mollie_create_mandate sends idempotency key" do
      received_args = nil
      response = fake_mollie_mandate(id: "mdt_idem123")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Customer::Mandate.stub(:create, fake_create) do
        @org.mollie_create_mandate(
          method: "directdebit",
          consumer_name: "Acme Corp",
          consumer_account: "NL55INGB0000000000"
        )
      end

      assert received_args[:idempotency_key].present?, "idempotency_key should be present"
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "mollie_revoke_mandate calls Mollie API and updates status to invalid" do
      mandate = mollie_pay_mandates(:acme_mandate)
      assert_equal "valid", mandate.status

      stub_mollie_mandate_revoke do
        result = @org.mollie_revoke_mandate(mandate)
        assert_equal mandate, result
      end

      assert_equal "invalid", mandate.reload.status
    end

    test "mollie_revoke_mandate works with correct customer_id" do
      mandate = mollie_pay_mandates(:acme_mandate)
      received_id = nil
      received_options = nil
      fake_delete = ->(id, **opts) { received_id = id; received_options = opts; nil }

      Mollie::Customer::Mandate.stub(:delete, fake_delete) do
        @org.mollie_revoke_mandate(mandate)
      end

      assert_equal mandate.mollie_id, received_id
      assert_equal @org.mollie_customer.mollie_id, received_options[:customer_id]
    end

    test "mollie_revoke_mandate raises for a mandate of another customer and leaves it valid" do
      other_org = Organization.create!(name: "Other Org", email: "other@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_mdt", owner: other_org)
      other_mandate = MolliePay::Mandate.create!(
        customer: other_customer, mollie_id: "mdt_other", status: "valid", method: "directdebit"
      )

      Mollie::Customer::Mandate.stub(:delete, ->(*) { flunk "Mollie should not be called" }) do
        assert_raises(MolliePay::Error) { @org.mollie_revoke_mandate(other_mandate) }
      end

      assert_equal "valid", other_mandate.reload.status
    end

    # === Named subscriptions ===

    test "mollie_subscribe creates named subscription" do
      stub_mollie_subscription_create(id: "sub_new_addon") do
        subscription = @org.mollie_subscribe(
          amount: BigDecimal("10.00"),
          interval: "1 month",
          description: "Analytics addon",
          name: "reporting"
        )

        assert_equal "sub_new_addon", subscription.mollie_id
        assert_equal "reporting", subscription.name
      end
    end

    test "mollie_subscribe passes name in Mollie metadata" do
      received_args = nil
      response = fake_mollie_subscription(id: "sub_meta_test")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Customer::Subscription.stub(:create, fake_create) do
        @org.mollie_subscribe(
          amount: BigDecimal("10.00"),
          interval: "1 month",
          description: "With metadata",
          name: "reporting"
        )
      end

      assert_equal({ mollie_pay_name: "reporting" }, received_args[:metadata])
    end

    test "mollie_subscribe idempotency guard is scoped by name" do
      # acme_monthly (default) and acme_addon (analytics_addon) are both active
      assert @org.mollie_subscribed?(name: "default")
      assert @org.mollie_subscribed?(name: "analytics_addon")

      # Creating a new name should work (not return existing default)
      stub_mollie_subscription_create(id: "sub_new_name") do
        subscription = @org.mollie_subscribe(
          amount: BigDecimal("5.00"),
          interval: "1 month",
          description: "New addon",
          name: "reporting"
        )

        assert_equal "sub_new_name", subscription.mollie_id
        assert_equal "reporting", subscription.name
      end
    end

    test "mollie_subscribe returns existing for same name" do
      existing = mollie_pay_subscriptions(:acme_addon)
      assert_equal "analytics_addon", existing.name

      result = @org.mollie_subscribe(
        amount: BigDecimal("99.99"),
        interval: "1 year",
        description: "Different params",
        name: "analytics_addon"
      )

      assert_equal existing, result
    end

    test "mollie_subscribed? scoped by name" do
      assert @org.mollie_subscribed?(name: "default")
      assert @org.mollie_subscribed?(name: "analytics_addon")
      assert_not @org.mollie_subscribed?(name: "nonexistent")
    end

    test "mollie_subscription scoped by name" do
      assert_equal mollie_pay_subscriptions(:acme_monthly), @org.mollie_subscription(name: "default")
      assert_equal mollie_pay_subscriptions(:acme_addon), @org.mollie_subscription(name: "analytics_addon")
      assert_nil @org.mollie_subscription(name: "nonexistent")
    end

    test "mollie_cancel_subscription cancels named subscription" do
      addon = mollie_pay_subscriptions(:acme_addon)
      assert addon.active?

      fake_cancel = ->(id, **_opts) { nil }
      Mollie::Customer::Subscription.stub(:cancel, fake_cancel) do
        @org.mollie_cancel_subscription(name: "analytics_addon")
      end

      assert_equal "canceled", addon.reload.status
      assert_not_nil addon.canceled_at
      # Default subscription should still be active
      assert @org.mollie_subscribed?(name: "default")
    end

    test "mollie_cancel_subscription raises for nonexistent name" do
      assert_raises(MolliePay::SubscriptionNotFound) do
        @org.mollie_cancel_subscription(name: "nonexistent")
      end
    end

    # === Subscription swap ===

    test "mollie_swap_subscription updates amount on active subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      assert_equal BigDecimal("25.00"), subscription.amount

      stub_mollie_subscription_update do
        result = @org.mollie_swap_subscription(amount: BigDecimal("49.99"))
        assert_equal subscription, result
      end

      assert_equal BigDecimal("49.99"), subscription.reload.amount
      assert_equal "1 month", subscription.interval
    end

    test "mollie_swap_subscription updates interval on active subscription" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      stub_mollie_subscription_update do
        @org.mollie_swap_subscription(interval: "1 year")
      end

      assert_equal "1 year", subscription.reload.interval
      assert_equal BigDecimal("25.00"), subscription.amount
    end

    test "mollie_swap_subscription updates both amount and interval" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      stub_mollie_subscription_update do
        @org.mollie_swap_subscription(amount: BigDecimal("99.99"), interval: "1 year")
      end

      assert_equal BigDecimal("99.99"), subscription.reload.amount
      assert_equal "1 year", subscription.interval
    end

    test "mollie_swap_subscription sends only changed values to Mollie" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      received_params = nil
      fake_update = ->(id, **params) { received_params = params; OpenStruct.new(id: id, status: "active") }

      Mollie::Customer::Subscription.stub(:update, fake_update) do
        @org.mollie_swap_subscription(amount: BigDecimal("49.99"))
      end

      assert_equal({ currency: "EUR", value: "49.99" }, received_params[:amount])
      assert_nil received_params[:interval]
    end

    test "mollie_swap_subscription is a no-op when nothing changed" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      api_called = false
      fake_update = ->(*, **) { api_called = true; OpenStruct.new }

      Mollie::Customer::Subscription.stub(:update, fake_update) do
        result = @org.mollie_swap_subscription(amount: subscription.amount)
        assert_equal subscription, result
      end

      assert_not api_called, "Should not call Mollie API when nothing changed"
    end

    test "mollie_swap_subscription raises when no active subscription" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")
      assert_raises(MolliePay::SubscriptionNotFound) do
        org.mollie_swap_subscription(amount: BigDecimal("49.99"))
      end
    end

    test "mollie_swap_subscription works with named subscriptions" do
      addon = mollie_pay_subscriptions(:acme_addon)
      assert_equal BigDecimal("10.00"), addon.amount

      stub_mollie_subscription_update do
        @org.mollie_swap_subscription(name: "analytics_addon", amount: BigDecimal("19.99"))
      end

      assert_equal BigDecimal("19.99"), addon.reload.amount
    end

    test "mollie_swap_subscription fires on_mollie_subscription_swapped hook" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      hook_called = false
      hook_sub = nil
      hook_prev_amount = nil
      hook_prev_interval = nil

      @org.define_singleton_method(:on_mollie_subscription_swapped) do |sub, previous_amount:, previous_interval:|
        hook_called = true
        hook_sub = sub
        hook_prev_amount = previous_amount
        hook_prev_interval = previous_interval
      end

      stub_mollie_subscription_update do
        @org.mollie_swap_subscription(amount: BigDecimal("49.99"), interval: "1 year")
      end

      assert hook_called, "on_mollie_subscription_swapped should have been called"
      assert_equal subscription, hook_sub
      assert_equal BigDecimal("25.00"), hook_prev_amount
      assert_equal "1 month", hook_prev_interval
    end

    test "mollie_swap_subscription does not fire hook on no-op" do
      hook_called = false
      @org.define_singleton_method(:on_mollie_subscription_swapped) { |*, **| hook_called = true }

      result = @org.mollie_swap_subscription(amount: BigDecimal("25.00"))

      assert_not hook_called, "Hook should not fire when nothing changed"
    end

    test "mollie_swap_subscription finds pending subscriptions" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      subscription.update!(status: "pending")

      stub_mollie_subscription_update do
        result = @org.mollie_swap_subscription(amount: BigDecimal("49.99"))
        assert_equal subscription, result
      end

      assert_equal BigDecimal("49.99"), subscription.reload.amount
    end

    test "mollie_swap_subscription does not find suspended subscriptions" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "suspended")

      assert_raises(MolliePay::SubscriptionNotFound) do
        @org.mollie_swap_subscription(amount: BigDecimal("49.99"))
      end
    end

    # === Idempotency keys ===

    test "mollie_pay_once sends idempotency key to Mollie" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_idem_once")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Test", redirect_url: "https://example.com/return")
      end

      assert received_args[:idempotency_key].present?, "idempotency_key should be present"
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "mollie_pay_first sends idempotency key to Mollie" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_idem_first")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(amount: BigDecimal("10.00"), description: "Test", redirect_url: "https://example.com/return")
      end

      assert received_args[:idempotency_key].present?
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "mollie_subscribe sends idempotency key to Mollie" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)

      received_args = nil
      response = fake_mollie_subscription(id: "sub_idem")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Customer::Subscription.stub(:create, fake_create) do
        @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Test")
      end

      assert received_args[:idempotency_key].present?
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "mollie_refund sends idempotency key to Mollie" do
      received_args = nil
      response = fake_mollie_refund(id: "re_idem")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment::Refund.stub(:create, fake_create) do
        @org.mollie_refund(mollie_pay_payments(:acme_oneoff))
      end

      assert received_args[:idempotency_key].present?
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "mollie_refund sends the idempotency key as a header on the refund POST" do
      payment = mollie_pay_payments(:acme_oneoff)

      webmock_mollie_refund_create(payment_id: payment.mollie_id) do
        @org.mollie_refund(payment)

        assert_requested :post, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}/refunds" do |request|
          request.headers["Idempotency-Key"].to_s.match?(/\A[0-9a-f-]{36}\z/)
        end
      end
    end

    test "customer creation sends idempotency key to Mollie" do
      org = Organization.create!(name: "Idem Org", email: "idem@org.nl")

      received_args = nil
      response = fake_mollie_customer(id: "cst_idem")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Customer.stub(:create, fake_create) do
        org.mollie_customer!
      end

      assert received_args[:idempotency_key].present?
      assert_match(/\A[0-9a-f-]{36}\z/, received_args[:idempotency_key])
    end

    test "a customer created again after a deletion is sent a new idempotency key, so Mollie creates a new customer" do
      org  = Organization.create!(name: "Again Org", email: "again@org.nl")
      keys = []
      fake_create = ->(**args) { keys << args[:idempotency_key]; fake_mollie_customer(id: "cst_again_#{keys.size}") }

      Mollie::Customer.stub(:create, fake_create) do
        Mollie::Customer.stub(:delete, nil) do
          org.mollie_customer!
          org.mollie_delete_customer
          Organization.find(org.id).mollie_customer!
        end
      end

      assert_equal 2, keys.size
      assert_not_equal keys[0], keys[1]
      assert_equal "cst_again_2", org.reload.mollie_customer.mollie_id
    end

    test "mollie_customer! returns the customer a concurrent call saved first" do
      org = Organization.create!(name: "Race Org", email: "race@org.nl")
      winner = nil
      fake_create = lambda do |**|
        winner = MolliePay::Customer.create!(owner: Organization.find(org.id), mollie_id: "cst_race")
        fake_mollie_customer(id: "cst_race")
      end

      customer = Mollie::Customer.stub(:create, fake_create) { org.mollie_customer! }

      assert_equal winner, customer
      assert_equal 1, MolliePay::Customer.where(owner: org).count
      assert_no_enqueued_jobs only: DeleteMollieCustomerJob
    end

    test "mollie_customer! returns the customer a concurrent call saved first and has its own deleted at Mollie" do
      org = Organization.create!(name: "Race Org", email: "race@org.nl")
      winner = nil
      fake_create = lambda do |**|
        winner = MolliePay::Customer.create!(owner: Organization.find(org.id), mollie_id: "cst_race_first")
        fake_mollie_customer(id: "cst_race_second")
      end

      customer = Mollie::Customer.stub(:create, fake_create) { org.mollie_customer! }

      assert_equal winner, customer
      assert_equal 1, MolliePay::Customer.where(owner: org).count
      assert_enqueued_with job: DeleteMollieCustomerJob, args: [ "cst_race_second" ]
    end

    test "mollie_customer! still raises when the Mollie id belongs to another owner's customer" do
      org = Organization.create!(name: "Race Org", email: "race@org.nl")
      MolliePay::Customer.create!(owner: Organization.create!(name: "Other Org"), mollie_id: "cst_taken")

      Mollie::Customer.stub(:create, fake_mollie_customer(id: "cst_taken")) do
        assert_raises(ActiveRecord::RecordInvalid) { org.mollie_customer! }
      end
      assert_nil org.reload.mollie_customer
      assert_no_enqueued_jobs only: DeleteMollieCustomerJob
    end

    test "on_mollie_* hooks are defined and callable" do
      payment      = mollie_pay_payments(:acme_first)
      subscription = mollie_pay_subscriptions(:acme_monthly)
      mandate      = mollie_pay_mandates(:acme_mandate)
      refund       = mollie_pay_refunds(:acme_refund)

      assert_nothing_raised do
        @org.on_mollie_payment_paid(payment)
        @org.on_mollie_payment_failed(payment)
        @org.on_mollie_payment_canceled(payment)
        @org.on_mollie_payment_authorized(payment)
        @org.on_mollie_payment_expired(payment)
        @org.on_mollie_first_payment_paid(payment)
        @org.on_mollie_subscription_charged(payment)
        @org.on_mollie_subscription_canceled(subscription)
        @org.on_mollie_subscription_suspended(subscription)
        @org.on_mollie_subscription_completed(subscription)
        @org.on_mollie_mandate_created(mandate)
        @org.on_mollie_refund_processed(refund)
      end
    end

    # === Payment update & cancel ===

    test "mollie_update_payment calls Mollie API with provided params" do
      payment = mollie_pay_payments(:acme_oneoff)
      received_id = nil
      received_params = nil
      fake_update = ->(id, params) { received_id = id; received_params = params; OpenStruct.new }

      Mollie::Payment.stub(:update, fake_update) do
        @org.mollie_update_payment(payment, description: "Updated", metadata: { order: 42 })
      end

      assert_equal payment.mollie_id, received_id
      assert_equal "Updated", received_params[:description]
      assert_equal({ order: 42 }, received_params[:metadata])
      assert_nil received_params[:redirectUrl]
    end

    test "mollie_update_payment only sends non-nil params" do
      payment = mollie_pay_payments(:acme_oneoff)
      received_params = nil
      fake_update = ->(_, params) { received_params = params; OpenStruct.new }

      Mollie::Payment.stub(:update, fake_update) do
        @org.mollie_update_payment(payment, redirect_url: "https://example.com/new-return")
      end

      assert_equal({ redirectUrl: "https://example.com/new-return" }, received_params)
    end

    test "mollie_update_payment skips API call when no params provided" do
      payment = mollie_pay_payments(:acme_oneoff)
      api_called = false
      fake_update = ->(_, _) { api_called = true; OpenStruct.new }

      Mollie::Payment.stub(:update, fake_update) do
        result = @org.mollie_update_payment(payment)
        assert_equal payment, result
      end

      assert_not api_called, "Should not call Mollie API with empty params"
    end

    test "mollie_update_payment returns the payment" do
      payment = mollie_pay_payments(:acme_oneoff)

      Mollie::Payment.stub(:update, OpenStruct.new) do
        result = @org.mollie_update_payment(payment, description: "Test")
        assert_equal payment, result
      end
    end

    test "mollie_update_payment raises for payment not belonging to this customer" do
      other_org = Organization.create!(name: "Other Org", email: "other@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_upd", owner: other_org)
      other_payment = MolliePay::Payment.create!(
        customer: other_customer, mollie_id: "tr_other_upd",
        status: "open", amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff"
      )

      assert_raises(MolliePay::Error) do
        @org.mollie_update_payment(other_payment, description: "Nope")
      end
    end

    test "mollie_cancel_payment cancels a cancelable payment" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_payment = OpenStruct.new(cancelable?: true)

      Mollie::Payment.stub(:get, mollie_payment) do
        Mollie::Payment.stub(:delete, nil) do
          @org.mollie_cancel_payment(payment)
        end
      end

      assert_equal "canceled", payment.reload.status
      assert_not_nil payment.canceled_at
    end

    test "mollie_cancel_payment raises for non-cancelable payment" do
      payment = mollie_pay_payments(:acme_first)
      mollie_payment = OpenStruct.new(cancelable?: false)

      Mollie::Payment.stub(:get, mollie_payment) do
        assert_raises(MolliePay::PaymentNotCancelable) do
          @org.mollie_cancel_payment(payment)
        end
      end
    end

    test "mollie_cancel_payment does not overwrite existing canceled_at" do
      payment = mollie_pay_payments(:acme_oneoff)
      original_time = 1.day.ago
      payment.update!(status: "canceled", canceled_at: original_time)
      mollie_payment = OpenStruct.new(cancelable?: true)

      Mollie::Payment.stub(:get, mollie_payment) do
        Mollie::Payment.stub(:delete, nil) do
          @org.mollie_cancel_payment(payment)
        end
      end

      assert_in_delta original_time, payment.reload.canceled_at, 1.second
    end

    test "mollie_cancel_payment raises for payment not belonging to this customer" do
      other_org = Organization.create!(name: "Other Org", email: "other@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_can", owner: other_org)
      other_payment = MolliePay::Payment.create!(
        customer: other_customer, mollie_id: "tr_other_can",
        status: "open", amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff"
      )

      assert_raises(MolliePay::Error) do
        @org.mollie_cancel_payment(other_payment)
      end
    end

    # === Customer update & delete ===

    test "mollie_update_customer calls Mollie API with provided params" do
      received_id = nil
      received_params = nil
      fake_update = ->(id, params) { received_id = id; received_params = params; OpenStruct.new }

      Mollie::Customer.stub(:update, fake_update) do
        @org.mollie_update_customer(name: "New Name", email: "new@acme.nl")
      end

      assert_equal @org.mollie_customer.mollie_id, received_id
      assert_equal "New Name", received_params[:name]
      assert_equal "new@acme.nl", received_params[:email]
    end

    test "mollie_update_customer only sends non-nil params" do
      received_params = nil
      fake_update = ->(_, params) { received_params = params; OpenStruct.new }

      Mollie::Customer.stub(:update, fake_update) do
        @org.mollie_update_customer(name: "Only Name")
      end

      assert_equal({ name: "Only Name" }, received_params)
    end

    test "mollie_update_customer skips API call when no params provided" do
      api_called = false
      fake_update = ->(_, _) { api_called = true; OpenStruct.new }

      Mollie::Customer.stub(:update, fake_update) do
        result = @org.mollie_update_customer
        assert_equal @org.mollie_customer, result
      end

      assert_not api_called, "Should not call Mollie API with empty params"
    end

    test "mollie_update_customer raises when no mollie_customer exists" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")

      assert_raises(MolliePay::Error, "No Mollie customer exists") do
        org.mollie_update_customer(name: "Nope")
      end
    end

    test "mollie_update_customer returns the mollie_customer" do
      Mollie::Customer.stub(:update, OpenStruct.new) do
        result = @org.mollie_update_customer(name: "Updated")
        assert_equal @org.mollie_customer, result
      end
    end

    test "mollie_delete_customer calls Mollie API and destroys local record" do
      customer = @org.mollie_customer

      Mollie::Customer.stub(:delete, nil) do
        @org.mollie_delete_customer
      end

      assert_nil @org.reload.mollie_customer
    end

    test "mollie_customer! creates a new customer after mollie_delete_customer on the same owner" do
      Mollie::Customer.stub(:delete, nil) do
        @org.mollie_delete_customer
      end

      customer = Mollie::Customer.stub(:create, fake_mollie_customer(id: "cst_after_delete")) do
        @org.mollie_customer!
      end

      assert_equal "cst_after_delete", customer.mollie_id
      assert_equal customer, @org.reload.mollie_customer
    end

    test "mollie_delete_customer cascades destroy to associated records" do
      customer = @org.mollie_customer
      payment_count = customer.payments.count
      assert payment_count > 0

      Mollie::Customer.stub(:delete, nil) do
        @org.mollie_delete_customer
      end

      assert_nil @org.reload.mollie_customer
      assert_equal 0, MolliePay::Payment.where(customer_id: customer.id).count
    end

    test "mollie_delete_customer raises when no mollie_customer exists" do
      org = Organization.create!(name: "New Org", email: "new@org.nl")

      assert_raises(MolliePay::Error, "No Mollie customer exists") do
        org.mollie_delete_customer
      end
    end

    # === Sales Invoices (beta) ===

    test "mollie_create_sales_invoice persists a local SalesInvoice record" do
      mollie_response = fake_mollie_sales_invoice_response(id: "invoice_persist", status: "draft")

      MolliePay.stub(:create_sales_invoice, mollie_response) do
        invoice = @org.mollie_create_sales_invoice(
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]
        )

        assert_instance_of MolliePay::SalesInvoice, invoice
        assert invoice.persisted?
        assert_equal "invoice_persist", invoice.mollie_id
        assert_equal "draft", invoice.status
        assert_equal @org.mollie_customer, invoice.customer
      end
    end

    test "mollie_create_sales_invoice persists an invoice Mollie is still issuing" do
      mollie_response = fake_mollie_sales_invoice_response(id: "invoice_issuing", status: "issuing")

      MolliePay.stub(:create_sales_invoice, mollie_response) do
        invoice = @org.mollie_create_sales_invoice(
          status: "issued",
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]
        )

        assert invoice.persisted?
        assert_equal "issuing", invoice.status
      end
    end

    test "mollie_create_sales_invoice auto-populates consumer recipient" do
      received_recipient = nil
      original_create = MolliePay.method(:create_sales_invoice)
      fake_create = ->(**args) {
        received_recipient = args[:recipient]
        fake_mollie_sales_invoice_response(id: "invoice_recip", status: "draft")
      }

      MolliePay.stub(:create_sales_invoice, fake_create) do
        @org.mollie_create_sales_invoice(
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]
        )
      end

      assert_equal "consumer", received_recipient[:type]
      assert_equal "Acme Corp", received_recipient[:given_name]
      assert_equal "billing@acme.nl", received_recipient[:email]
    end

    test "mollie_create_sales_invoice explicit recipient overrides auto-populated" do
      received_recipient = nil
      fake_create = ->(**args) {
        received_recipient = args[:recipient]
        fake_mollie_sales_invoice_response(id: "invoice_override", status: "draft")
      }

      explicit = { type: "business", organization_name: "Override B.V.", email: "override@test.nl" }

      MolliePay.stub(:create_sales_invoice, fake_create) do
        @org.mollie_create_sales_invoice(
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
          recipient: explicit
        )
      end

      assert_equal "business", received_recipient[:type]
      assert_equal "Override B.V.", received_recipient[:organization_name]
    end

    test "mollie_create_sales_invoice fires on_mollie_sales_invoice_issued for issued status" do
      mollie_response = fake_mollie_sales_invoice_response(id: "invoice_issued_hook", status: "issued")
      MolliePay.stub(:create_sales_invoice, mollie_response) do
        @org.mollie_create_sales_invoice(
          status: "issued",
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]
        )
      end

      invoice = SalesInvoice.find_by!(mollie_id: "invoice_issued_hook")
      assert_enqueued_with job: NotifyBillableJob, args: [ @org, :on_mollie_sales_invoice_issued, invoice ]
    end

    test "mollie_create_sales_invoice forwards caller-supplied idempotency_key in header only and persists locally" do
      url = "#{MOLLIE_API_BASE}/sales-invoices"
      captured_request = nil
      stub_request(:post, url).to_return do |request|
        captured_request = request
        {
          status:  201,
          body:    mollie_fixture("sales_invoice", id: "invoice_billable_idem1", status: "issued"),
          headers: { "Content-Type" => "application/hal+json" }
        }
      end

      invoice = @org.mollie_create_sales_invoice(
        status: "issued",
        lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
        idempotency_key: "sub-inv-tr_123"
      )

      assert_instance_of SalesInvoice, invoice
      assert invoice.persisted?
      assert_equal "invoice_billable_idem1", invoice.mollie_id
      assert_equal @org.mollie_customer, invoice.customer
      assert_equal "sub-inv-tr_123", captured_request.headers["Idempotency-Key"]
      parsed_body = JSON.parse(captured_request.body)
      refute parsed_body.key?("idempotencyKey")
      refute parsed_body.key?("idempotency_key")
      assert_requested :post, url, times: 1
    ensure
      WebMock.reset!
    end

    test "mollie_create_sales_invoice generates a UUIDv4 Idempotency-Key when omitted or nil" do
      url = "#{MOLLIE_API_BASE}/sales-invoices"
      uuid_v4 = /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

      [ [ "invoice_billable_uuid1", {} ], [ "invoice_billable_uuid2", { idempotency_key: nil } ] ].each do |invoice_id, extra_args|
        captured_request = nil
        stub_request(:post, url).to_return do |request|
          captured_request = request
          {
            status:  201,
            body:    mollie_fixture("sales_invoice", id: invoice_id, status: "draft"),
            headers: { "Content-Type" => "application/hal+json" }
          }
        end

        @org.mollie_create_sales_invoice(
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
          **extra_args
        )

        assert_match uuid_v4, captured_request.headers["Idempotency-Key"].to_s
      ensure
        WebMock.reset!
      end
    end

    test "mollie_create_sales_invoice rejects invalid or string-keyed idempotency_key before creating a customer or calling Mollie" do
      customerless_org = Organization.create!(name: "No Customer Invoice Org", email: "nocust-si@org.nl")
      lines = [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]

      assert_no_difference -> { Customer.count } do
        [
          { idempotency_key: "" },
          { idempotency_key: "   " },
          { idempotency_key: "key\r\nX-Injected: 1" },
          { idempotency_key: "key\nline2" },
          { idempotency_key: "key\0nul" },
          { idempotency_key: false },
          { idempotency_key: 123 },
          { "idempotency_key" => "sub-inv-1" },
          { "idempotency_key" => nil },
          ActiveSupport::HashWithIndifferentAccess.new("idempotency_key" => "sub-inv-1")
        ].each do |bad_args|
          assert_raises(ArgumentError) do
            customerless_org.mollie_create_sales_invoice(lines: lines, **bad_args)
          end
        end
      end

      assert_nil customerless_org.reload.mollie_customer
      assert_not_requested :any, %r{\Ahttps?://}
    end

    test "mollie_create_sales_invoice retry returns existing paid invoice unchanged when Mollie replays issued response" do
      url = "#{MOLLIE_API_BASE}/sales-invoices"
      replayed_body = mollie_fixture("sales_invoice", id: "invoice_retry_paid", status: "issued")
      stub_request(:post, url).to_return(
        status:  201,
        body:    replayed_body,
        headers: { "Content-Type" => "application/hal+json" }
      )

      first = @org.mollie_create_sales_invoice(
        status: "issued",
        lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
        idempotency_key: "sub-inv-retry-1"
      )
      assert_equal "issued", first.status
      assert_enqueued_jobs 1, only: NotifyBillableJob

      clear_enqueued_jobs
      paid_at = 5.minutes.ago.change(usec: 0)
      first.update!(status: "paid", paid_at: paid_at, sync_version: 2)

      retried = nil
      assert_no_enqueued_jobs only: NotifyBillableJob do
        retried = @org.mollie_create_sales_invoice(
          status: "issued",
          lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
          idempotency_key: "sub-inv-retry-1"
        )
      end

      assert_equal first.id, retried.id
      assert_equal "paid", retried.status
      assert_equal paid_at, retried.paid_at
      assert_equal 2, retried.sync_version
      assert_equal "paid", first.reload.status
      assert_equal paid_at, first.paid_at
      assert_requested :post, url, times: 2
    ensure
      WebMock.reset!
    end

    test "mollie_create_sales_invoice raises MolliePay::Error on cross-customer idempotent replay collision" do
      existing = mollie_pay_sales_invoices(:acme_issued)
      original_customer_id = existing.customer_id

      other_org = Organization.create!(name: "Collision Org", email: "collision@org.nl")
      Customer.create!(owner: other_org, mollie_id: "cst_collision")

      url = "#{MOLLIE_API_BASE}/sales-invoices"
      stub_request(:post, url).to_return(
        status:  201,
        body:    mollie_fixture("sales_invoice", id: existing.mollie_id, status: "issued"),
        headers: { "Content-Type" => "application/hal+json" }
      )

      assert_no_enqueued_jobs only: NotifyBillableJob do
        assert_raises(MolliePay::Error) do
          other_org.mollie_create_sales_invoice(
            status: "issued",
            lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
            idempotency_key: "shared-collision-key"
          )
        end
      end

      assert_equal original_customer_id, existing.reload.customer_id
    ensure
      WebMock.reset!
    end

    test "mollie_mark_invoice_paid updates Mollie and local record" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      assert invoice.issued?

      fake_update = ->(_id, **_attrs) { fake_mollie_sales_invoice_response(id: invoice.mollie_id, status: "paid") }

      MolliePay.stub(:update_sales_invoice, fake_update) do
        result = @org.mollie_mark_invoice_paid(invoice)

        assert_equal "paid", result.status
        assert_not_nil result.paid_at
        assert_equal invoice, result
      end
    end

    test "mollie_mark_invoice_paid fires on_mollie_sales_invoice_paid hook" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      hook_called = false
      @org.define_singleton_method(:on_mollie_sales_invoice_paid) { |_inv| hook_called = true }

      fake_update = ->(_id, **_attrs) { fake_mollie_sales_invoice_response(id: invoice.mollie_id, status: "paid") }
      MolliePay.stub(:update_sales_invoice, fake_update) do
        @org.mollie_mark_invoice_paid(invoice)
      end

      assert hook_called, "on_mollie_sales_invoice_paid should have been called"
    end

    test "mollie_mark_invoice_paid does not double-fire hook or overwrite paid_at when webhook already marked it paid" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      webhook_paid_at = 2.minutes.ago.change(usec: 0)
      hook_calls = 0
      @org.define_singleton_method(:on_mollie_sales_invoice_paid) { |_inv| hook_calls += 1 }

      fake_update = ->(id, **_attrs) do
        # Webhook wins the issued -> paid transition while MolliePay.update_sales_invoice is in flight.
        SalesInvoice.where(id: invoice.id).update_all(status: "paid", paid_at: webhook_paid_at, sync_version: 1)
        fake_mollie_sales_invoice_response(id: id, status: "paid")
      end

      result = MolliePay.stub(:update_sales_invoice, fake_update) do
        @org.mollie_mark_invoice_paid(invoice)
      end

      assert_equal "paid", result.status
      assert_equal webhook_paid_at, result.paid_at
      assert_equal 0, hook_calls
    end

    test "mollie_revoke_mandate followed by stale valid mandate sync keeps mandate invalid" do
      mandate = mollie_pay_mandates(:acme_mandate)

      Mollie::Customer::Mandate.stub(:delete, nil) do
        @org.mollie_revoke_mandate(mandate)
      end

      stale = OpenStruct.new(id: mandate.mollie_id, status: "valid", method: mandate.method)
      Mandate.record_from_mollie_mandate(stale, mandate.customer)

      assert_equal "invalid", mandate.reload.status
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "mollie_cancel_payment bumps sync_version and leaves already-paid payment paid" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_payment = OpenStruct.new(cancelable?: true)

      Mollie::Payment.stub(:get, mollie_payment) do
        Mollie::Payment.stub(:delete, nil) do
          @org.mollie_cancel_payment(payment)
        end
      end

      assert_equal "canceled", payment.reload.status
      assert_equal 1, payment.sync_version

      racing_payment = Payment.create!(
        customer:      mollie_pay_customers(:acme),
        mollie_id:     "tr_cancel_race_paid",
        status:        "open",
        amount:        BigDecimal("15.00"),
        currency:      "EUR",
        sequence_type: "oneoff"
      )
      paid_version = nil

      Mollie::Payment.stub(:get, mollie_payment) do
        Mollie::Payment.stub(:delete, ->(_id) {
          racing_payment.update_columns(status: "paid", paid_at: Time.current, sync_version: 2)
          paid_version = 2
          nil
        }) do
          result = @org.mollie_cancel_payment(racing_payment)
          assert_equal "paid", result.status
          assert_nil result.canceled_at
          assert_equal paid_version, result.sync_version
        end
      end

      assert_equal "paid", racing_payment.reload.status
      assert_nil racing_payment.canceled_at
      assert_equal paid_version, racing_payment.sync_version
    end

    test "mollie_cancel_subscription and mollie_swap_subscription bump sync_version" do
      subscription = mollie_pay_subscriptions(:acme_monthly)

      Mollie::Customer::Subscription.stub(:update, OpenStruct.new) do
        @org.mollie_swap_subscription(amount: BigDecimal("49.99"))
      end
      assert_equal 1, subscription.reload.sync_version

      Mollie::Customer::Subscription.stub(:cancel, OpenStruct.new) do
        @org.mollie_cancel_subscription
      end
      assert_equal 2, subscription.reload.sync_version
      assert_equal "canceled", subscription.status
    end

    test "mollie_swap_subscription skips swap hook when subscription is canceled concurrently" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      original_amount = subscription.amount
      original_interval = subscription.interval
      hook_calls = 0

      @org.define_singleton_method(:on_mollie_subscription_swapped) { |*_args, **_kwargs| hook_calls += 1 }

      Mollie::Customer::Subscription.stub(:update, ->(*_args, **_kwargs) {
        subscription.mark_canceled!
        OpenStruct.new
      }) do
        result = @org.mollie_swap_subscription(amount: BigDecimal("49.99"), interval: "1 year")
        assert_equal "canceled", result.status
        assert_equal original_amount, result.amount
        assert_equal original_interval, result.interval
      end

      assert_equal 0, hook_calls
      assert_equal "canceled", subscription.reload.status
      assert_equal original_amount, subscription.amount
      assert_equal original_interval, subscription.interval
    end

    test "mollie_mark_invoice_paid sends correct params to Mollie" do
      invoice = mollie_pay_sales_invoices(:acme_issued)
      received_id = nil
      received_attrs = nil

      fake_update = ->(id, **attrs) {
        received_id = id
        received_attrs = attrs
        fake_mollie_sales_invoice_response(id: id, status: "paid")
      }

      MolliePay.stub(:update_sales_invoice, fake_update) do
        @org.mollie_mark_invoice_paid(invoice, source: "payment")
      end

      assert_equal invoice.mollie_id, received_id
      assert_equal "paid", received_attrs[:status]
      assert_equal({ source: "payment" }, received_attrs[:payment_details])
    end

    test "mollie_mark_invoice_paid raises for an invoice of another customer and leaves it issued" do
      other_org = Organization.create!(name: "Other Org", email: "other@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_inv", owner: other_org)
      other_invoice = MolliePay::SalesInvoice.create!(customer: other_customer, mollie_id: "invoice_other", status: "issued")

      MolliePay.stub(:update_sales_invoice, ->(*, **) { flunk "Mollie should not be called" }) do
        assert_raises(MolliePay::Error) { @org.mollie_mark_invoice_paid(other_invoice) }
      end

      assert other_invoice.reload.issued?
    end

    test "mollie_mark_invoice_paid raises for non-issued invoice" do
      invoice = mollie_pay_sales_invoices(:acme_draft)
      assert invoice.draft?

      assert_raises(MolliePay::InvoiceNotUpdatable) do
        @org.mollie_mark_invoice_paid(invoice)
      end
    end

    test "mollie_sales_invoices returns association" do
      assert_includes @org.mollie_sales_invoices, mollie_pay_sales_invoices(:acme_draft)
      assert_includes @org.mollie_sales_invoices, mollie_pay_sales_invoices(:acme_issued)
    end

    test "mollie_sales_invoice delegates to MolliePay" do
      called_with_id = nil
      fake_get = ->(id) { called_with_id = id; OpenStruct.new(id: id, status: "draft") }

      MolliePay.stub(:sales_invoice, fake_get) do
        @org.mollie_sales_invoice("invoice_abc123")
      end

      assert_equal "invoice_abc123", called_with_id
    end

    test "mollie_refund raises error for payment not belonging to this customer" do
      other_org = Organization.create!(name: "Other Org", email: "other@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other", owner: other_org)
      other_payment = MolliePay::Payment.create!(
        customer: other_customer,
        mollie_id: "tr_other",
        status: "paid",
        amount: BigDecimal("50.00"),
        currency: "EUR",
        sequence_type: "oneoff",
        paid_at: Time.current
      )

      assert_raises(MolliePay::Error) do
        @org.mollie_refund(other_payment)
      end
    end

    # === Pay later (Billink): lines, addresses, capture mode, locale ===

    test "mollie_pay_once passes lines, billing address, capture mode and locale to Mollie API" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_billink")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("121.00"),
          description: "Order 1001",
          redirect_url: "https://example.com/return",
          method: "billink",
          capture_mode: "manual",
          locale: "nl_NL",
          billing_address: {
            given_name: "Jan", family_name: "Jansen", street_and_number: "Keizersgracht 126",
            postal_code: "1015 CW", city: "Amsterdam", country: "NL", email: "jan@example.com"
          },
          lines: [ {
            description: "Widget", quantity: 1, unit_price: BigDecimal("121.00"),
            total_amount: BigDecimal("121.00"), vat_rate: "21.00", vat_amount: BigDecimal("21.00")
          } ]
        )
      end

      assert_equal "billink", received_args[:method]
      assert_equal "manual", received_args[:captureMode]
      assert_equal "nl_NL", received_args[:locale]
      assert_equal "Keizersgracht 126", received_args[:billingAddress][:streetAndNumber]
      assert_equal "1015 CW", received_args[:billingAddress][:postalCode]
      assert_equal({ currency: "EUR", value: "121.00" }, received_args[:lines].first[:unitPrice])
      assert_equal({ currency: "EUR", value: "21.00" }, received_args[:lines].first[:vatAmount])
    end

    test "mollie_pay_once passes shipping address to Mollie API" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_shipping")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(
          amount: BigDecimal("10.00"),
          description: "Shipped",
          redirect_url: "https://example.com/return",
          shipping_address: { given_name: "Jan", country: "NL" }
        )
      end

      assert_equal({ givenName: "Jan", country: "NL" }, received_args[:shippingAddress])
    end

    test "mollie_pay_once without new arguments sends exactly the existing keys" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_existing_keys")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Plain", redirect_url: "https://example.com/return")
      end

      assert_equal EXISTING_PAYMENT_CREATE_KEYS, received_args.keys.sort
    end

    test "mollie_pay_first sends exactly the existing keys" do
      received_args = nil
      response = fake_mollie_payment(id: "tr_first_keys")
      fake_create = ->(**args) { received_args = args; response }

      Mollie::Payment.stub(:create, fake_create) do
        @org.mollie_pay_first(amount: BigDecimal("1.00"), description: "Setup", redirect_url: "https://example.com/return")
      end

      assert_equal EXISTING_PAYMENT_CREATE_KEYS, received_args.keys.sort
    end

    test "mollie_pay_once with lines still creates the local payment record" do
      stub_mollie_payment_create(id: "tr_billink_local") do
        payment = @org.mollie_pay_once(
          amount: BigDecimal("121.00"),
          description: "Order 1001",
          redirect_url: "https://example.com/return",
          method: "billink",
          capture_mode: "manual",
          lines: [ { description: "Widget", quantity: 1, unit_price: BigDecimal("121.00"), total_amount: BigDecimal("121.00") } ]
        )

        assert_equal "tr_billink_local", payment.mollie_id
        assert_equal BigDecimal("121.00"), payment.amount
        assert_equal "oneoff", payment.sequence_type
      end
    end

    # === Capture and release authorization ===

    test "mollie_capture creates a full capture for a live authorized payment" do
      payment = mollie_pay_payments(:acme_authorized)
      received_args = nil
      fake_capture_create = ->(**args) { received_args = args; fake_mollie_capture(payment_id: payment.mollie_id) }

      Mollie::Payment.stub(:get, OpenStruct.new(authorized?: true)) do
        Mollie::Payment::Capture.stub(:create, fake_capture_create) do
          capture = @org.mollie_capture(payment)
          assert_match(/\Acpt_/, capture.id)
        end
      end

      assert_equal payment.mollie_id, received_args[:payment_id]
      assert received_args[:idempotency_key].present?
      assert_not received_args.key?(:amount)
      assert_equal "authorized", payment.reload.status
    end

    test "mollie_capture passes a partial amount in Mollie format" do
      payment = mollie_pay_payments(:acme_authorized)
      received_args = nil
      fake_capture_create = ->(**args) { received_args = args; fake_mollie_capture }

      Mollie::Payment.stub(:get, OpenStruct.new(authorized?: true)) do
        Mollie::Payment::Capture.stub(:create, fake_capture_create) do
          @org.mollie_capture(payment, amount: BigDecimal("50.00"))
        end
      end

      assert_equal({ currency: "EUR", value: "50.00" }, received_args[:amount])
    end

    test "mollie_capture raises when the live payment is not authorized" do
      payment = mollie_pay_payments(:acme_authorized)
      capture_called = false
      fake_capture_create = ->(**_args) { capture_called = true; fake_mollie_capture }

      Mollie::Payment.stub(:get, OpenStruct.new(authorized?: false)) do
        Mollie::Payment::Capture.stub(:create, fake_capture_create) do
          assert_raises(MolliePay::PaymentNotAuthorized) do
            @org.mollie_capture(payment)
          end
        end
      end

      assert_not capture_called
    end

    test "mollie_capture consults the live status, not the local one" do
      payment = mollie_pay_payments(:acme_oneoff)
      assert_equal "open", payment.status

      Mollie::Payment.stub(:get, OpenStruct.new(authorized?: true)) do
        Mollie::Payment::Capture.stub(:create, fake_mollie_capture) do
          assert_match(/\Acpt_/, @org.mollie_capture(payment).id)
        end
      end
    end

    test "mollie_capture raises for payment not belonging to this customer" do
      other_payment = create_foreign_authorized_payment("cap")
      get_called = false

      Mollie::Payment.stub(:get, ->(_id) { get_called = true; OpenStruct.new(authorized?: true) }) do
        assert_raises(MolliePay::Error) do
          @org.mollie_capture(other_payment)
        end
      end

      assert_not get_called
    end

    test "mollie_release_authorization releases a live authorized payment without local changes" do
      payment = mollie_pay_payments(:acme_authorized)
      received_options = nil
      mollie_payment = Object.new
      mollie_payment.define_singleton_method(:authorized?) { true }
      mollie_payment.define_singleton_method(:release_authorization) { |options = {}| received_options = options; true }

      Mollie::Payment.stub(:get, mollie_payment) do
        assert_equal true, @org.mollie_release_authorization(payment)
      end

      assert received_options[:idempotency_key].present?
      assert_equal "authorized", payment.reload.status
      assert_nil payment.canceled_at
    end

    test "mollie_release_authorization raises when the live payment is not authorized" do
      payment = mollie_pay_payments(:acme_first)

      Mollie::Payment.stub(:get, fake_mollie_authorizable_payment(status: "paid")) do
        assert_raises(MolliePay::PaymentNotAuthorized) do
          @org.mollie_release_authorization(payment)
        end
      end
    end

    test "mollie_release_authorization raises for payment not belonging to this customer" do
      other_payment = create_foreign_authorized_payment("rel")
      get_called = false

      Mollie::Payment.stub(:get, ->(_id) { get_called = true; OpenStruct.new(authorized?: true) }) do
        assert_raises(MolliePay::Error) do
          @org.mollie_release_authorization(other_payment)
        end
      end

      assert_not get_called
    end

    test "mollie_cancel_refund cancels queued and pending refunds through the payment refund endpoint without holding a transaction" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"

      %w[ queued pending ].each do |live_status|
        refund.update_columns(status: live_status, refunded_at: nil)
        baseline_transactions = ActiveRecord::Base.connection.open_transactions
        observed_transactions = []

        stub_request(:get, url).to_return do
          observed_transactions << ActiveRecord::Base.connection.open_transactions
          {
            status:  200,
            body:    mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_mollie_id, status: live_status),
            headers: { "Content-Type" => "application/hal+json" }
          }
        end
        stub_request(:delete, url).to_return do
          observed_transactions << ActiveRecord::Base.connection.open_transactions
          { status: 204, body: "", headers: {} }
        end

        result = @org.mollie_cancel_refund(refund)

        assert_same refund, result
        assert_equal "canceled", result.status
        assert result.canceled?
        assert_equal "canceled", refund.reload.status
        assert_requested :get, url, times: 1
        assert_requested :delete, url, times: 1
        assert_equal [ baseline_transactions, baseline_transactions ], observed_transactions
      ensure
        WebMock.reset!
      end
    end

    test "mollie_cancel_refund converges idempotently when live Mollie status is already canceled" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"

      stub_request(:get, url).to_return(
        status:  200,
        body:    mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_mollie_id, status: "canceled"),
        headers: { "Content-Type" => "application/hal+json" }
      )

      result = @org.mollie_cancel_refund(refund)

      assert_same refund, result
      assert_equal "canceled", result.status
      assert_equal "canceled", refund.reload.status
      assert_requested :get, url, times: 1
      assert_not_requested :delete, url
    end

    test "mollie_cancel_refund converges to canceled without DELETE when GET returns 404 and parent payment exists" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      refund_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"
      payment_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}"
      baseline_transactions = ActiveRecord::Base.connection.open_transactions
      observed_transactions = []

      stub_request(:get, refund_url).to_return do
        observed_transactions << ActiveRecord::Base.connection.open_transactions
        {
          status:  404,
          body:    { status: 404, title: "Not Found", detail: "No refund exists with token #{refund.mollie_id}" }.to_json,
          headers: { "Content-Type" => "application/hal+json" }
        }
      end
      stub_request(:get, payment_url).to_return do
        observed_transactions << ActiveRecord::Base.connection.open_transactions
        {
          status:  200,
          body:    mollie_fixture("payment", id: payment_mollie_id, status: "paid"),
          headers: { "Content-Type" => "application/hal+json" }
        }
      end

      result = @org.mollie_cancel_refund(refund)

      assert_same refund, result
      assert_equal "canceled", result.status
      assert result.canceled?
      assert_equal "canceled", refund.reload.status
      assert_requested :get, refund_url, times: 1
      assert_requested :get, payment_url, times: 1
      assert_not_requested :delete, refund_url
      assert_equal [ baseline_transactions, baseline_transactions ], observed_transactions
    end

    test "mollie_cancel_refund re-raises original GET 404 without changing local status when parent payment also returns 404" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      refund_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"
      payment_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}"

      stub_request(:get, refund_url).to_return(
        status:  404,
        body:    { status: 404, title: "Not Found", detail: "No refund exists with token #{refund.mollie_id}" }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:get, payment_url).to_return(
        status:  404,
        body:    { status: 404, title: "Not Found", detail: "No payment exists with token #{payment_mollie_id}" }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      error = assert_raises(Mollie::ResourceNotFoundError) do
        @org.mollie_cancel_refund(refund)
      end

      assert_includes error.message, refund.mollie_id
      assert_equal "queued", refund.reload.status
      assert_requested :get, refund_url, times: 1
      assert_requested :get, payment_url, times: 1
      assert_not_requested :delete, refund_url
    end

    test "mollie_cancel_refund propagates non-404 errors from parent payment lookup after GET 404 without changing local status" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      refund_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"
      payment_url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}"

      stub_request(:get, refund_url).to_return(
        status:  404,
        body:    { status: 404, title: "Not Found", detail: "No refund exists with token #{refund.mollie_id}" }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:get, payment_url).to_return(
        status:  500,
        body:    { status: 500, title: "Internal Server Error", detail: "Upstream error" }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      error = assert_raises(Mollie::RequestError) do
        @org.mollie_cancel_refund(refund)
      end

      assert_equal 500, error.status
      assert_equal "queued", refund.reload.status
      assert_requested :get, refund_url, times: 1
      assert_requested :get, payment_url, times: 1
      assert_not_requested :delete, refund_url
    end

    test "mollie_cancel_refund raises RefundNotCancelable without calling DELETE for non-cancelable live statuses" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"

      %w[ processing refunded failed ].each do |live_status|
        refund.update_columns(status: "queued", refunded_at: nil)

        stub_request(:get, url).to_return(
          status:  200,
          body:    mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_mollie_id, status: live_status),
          headers: { "Content-Type" => "application/hal+json" }
        )

        error = assert_raises(MolliePay::RefundNotCancelable) do
          @org.mollie_cancel_refund(refund)
        end

        assert_includes error.message, refund.mollie_id
        assert_equal "queued", refund.reload.status
        assert_requested :get, url, times: 1
        assert_not_requested :delete, url
      ensure
        WebMock.reset!
      end
    end

    test "mollie_cancel_refund rejects unauthorized, unsaved, nil, mutated-id, and blank-payment-id refunds before calling Mollie" do
      other_org = Organization.create!(name: "Other Refund Org", email: "other-ref@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_ref", owner: other_org)
      other_payment = MolliePay::Payment.create!(
        customer: other_customer, mollie_id: "tr_other_ref",
        status: "paid", amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff", paid_at: Time.current
      )
      other_refund = MolliePay::Refund.create!(
        payment: other_payment, mollie_id: "re_other_ref",
        status: "queued", amount: BigDecimal("50.00"), currency: "EUR"
      )

      unsaved_refund = MolliePay::Refund.new(
        payment: mollie_pay_payments(:acme_oneoff), mollie_id: "re_unsaved",
        status: "queued", amount: BigDecimal("10.00"), currency: "EUR"
      )

      mutated_id_refund = MolliePay::Refund.find(other_refund.id)
      mutated_id_refund.id = mollie_pay_refunds(:acme_refund).id

      blank_payment = MolliePay::Payment.create!(
        customer: mollie_pay_customers(:acme), mollie_id: nil,
        status: "open", amount: BigDecimal("25.00"), currency: "EUR", sequence_type: "oneoff"
      )
      blank_payment_refund = MolliePay::Refund.create!(
        payment: blank_payment, mollie_id: "re_blank_payment",
        status: "queued", amount: BigDecimal("25.00"), currency: "EUR"
      )

      customerless_org = Organization.create!(name: "No Customer", email: "nocust@org.nl")

      assert_raises(MolliePay::Error) { @org.mollie_cancel_refund(other_refund) }
      assert_raises(MolliePay::Error) { @org.mollie_cancel_refund(unsaved_refund) }
      assert_raises(MolliePay::Error) { @org.mollie_cancel_refund(nil) }
      assert_raises(MolliePay::Error) { @org.mollie_cancel_refund(mutated_id_refund) }
      assert_raises(MolliePay::Error) { @org.mollie_cancel_refund(blank_payment_refund) }
      assert_raises(MolliePay::Error) { customerless_org.mollie_cancel_refund(mollie_pay_refunds(:acme_refund)) }
      assert_not_requested :any, %r{#{MOLLIE_API_BASE}}
    end

    test "mollie_cancel_refund uses database-verified Mollie IDs even when in-memory refund attributes are tampered" do
      refund = mollie_pay_refunds(:acme_refund)
      db_refund_mollie_id = refund.mollie_id
      db_payment_mollie_id = refund.payment.mollie_id
      expected_url = "#{MOLLIE_API_BASE}/payments/#{db_payment_mollie_id}/refunds/#{db_refund_mollie_id}"

      other_org = Organization.create!(name: "Tamper Target", email: "tamper@org.nl")
      other_customer = MolliePay::Customer.create!(mollie_id: "cst_tamper", owner: other_org)
      other_payment = MolliePay::Payment.create!(
        customer: other_customer, mollie_id: "tr_tamper_target",
        status: "paid", amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff", paid_at: Time.current
      )

      refund.mollie_id = "re_tamper_target"
      refund.payment_id = other_payment.id
      refund.payment.mollie_id = "tr_tamper_override"

      stub_request(:get, expected_url).to_return(
        status:  200,
        body:    mollie_fixture("refund", id: db_refund_mollie_id, payment_id: db_payment_mollie_id, status: "queued"),
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:delete, expected_url).to_return(status: 204, body: "", headers: {})

      result = @org.mollie_cancel_refund(refund)

      assert_equal "canceled", result.status
      assert_equal db_refund_mollie_id, result.mollie_id
      assert_requested :get, expected_url, times: 1
      assert_requested :delete, expected_url, times: 1
    end

    test "mollie_cancel_refund propagates 422 and 404 errors from DELETE without changing local status" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"

      [
        [ 422, "Unprocessable Entity", "The refund cannot be canceled", Mollie::RequestError ],
        [ 404, "Not Found", "No refund exists with token #{refund.mollie_id}", Mollie::ResourceNotFoundError ]
      ].each do |http_status, title, detail, error_class|
        refund.update_columns(status: "queued", refunded_at: nil)

        stub_request(:get, url).to_return(
          status:  200,
          body:    mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_mollie_id, status: "queued"),
          headers: { "Content-Type" => "application/hal+json" }
        )
        stub_request(:delete, url).to_return(
          status:  http_status,
          body:    { status: http_status, title: title, detail: detail }.to_json,
          headers: { "Content-Type" => "application/hal+json" }
        )

        assert_raises(error_class) { @org.mollie_cancel_refund(refund) }
        assert_equal "queued", refund.reload.status
      ensure
        WebMock.reset!
      end
    end

    test "mollie_cancel_refund leaves a concurrently refunded row refunded when a webhook wins during DELETE" do
      refund = mollie_pay_refunds(:acme_refund)
      payment_mollie_id = refund.payment.mollie_id
      url = "#{MOLLIE_API_BASE}/payments/#{payment_mollie_id}/refunds/#{refund.mollie_id}"
      original_refunded_at = Time.current.change(usec: 0)

      stub_request(:get, url).to_return(
        status:  200,
        body:    mollie_fixture("refund", id: refund.mollie_id, payment_id: payment_mollie_id, status: "queued"),
        headers: { "Content-Type" => "application/hal+json" }
      )
      stub_request(:delete, url).to_return do
        MolliePay::Refund.where(id: refund.id).update_all(status: "refunded", refunded_at: original_refunded_at)
        { status: 204, body: "", headers: {} }
      end

      result = @org.mollie_cancel_refund(refund)

      assert_equal "refunded", result.status
      assert_equal original_refunded_at, result.refunded_at
      assert_equal "refunded", refund.reload.status
      assert_equal original_refunded_at, refund.refunded_at
    end

    private

      def create_foreign_authorized_payment(suffix)
        other_org = Organization.create!(name: "Other Org", email: "other-#{suffix}@org.nl")
        other_customer = MolliePay::Customer.create!(mollie_id: "cst_other_#{suffix}", owner: other_org)
        MolliePay::Payment.create!(
          customer: other_customer, mollie_id: "tr_other_#{suffix}",
          status: "authorized", amount: BigDecimal("50.00"), currency: "EUR", sequence_type: "oneoff"
        )
      end

      def with_mollie_subscription_delete(subscription, status:, title:, detail:)
        url = "#{MOLLIE_API_BASE}/customers/#{subscription.customer.mollie_id}/subscriptions/#{subscription.mollie_id}"
        stub_request(:delete, url)
          .to_return(status: status, body: { status: status, title: title, detail: detail }.to_json, headers: { "Content-Type" => "application/hal+json" })
        yield
      ensure
        WebMock.reset!
      end
  end
end
