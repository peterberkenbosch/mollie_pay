require "test_helper"

module MolliePay
  class TestHelperTest < ActiveSupport::TestCase
    setup do
      @org = organizations(:acme)
    end

    # ── Method-level stubs ───────────────────────────────────────────

    test "stub_mollie_capture_create stubs capture creation" do
      payment = mollie_pay_payments(:acme_authorized)

      stub_mollie_capture_create do
        capture = @org.mollie_capture(payment)
        assert_match(/\Acpt_/, capture.id)
      end
    end

    test "stub_mollie_capture_create accepts a non-authorized status" do
      payment = mollie_pay_payments(:acme_authorized)

      stub_mollie_capture_create(status: "open") do
        assert_raises(MolliePay::PaymentNotAuthorized) { @org.mollie_capture(payment) }
      end
    end

    test "stub_mollie_payment_release_authorization stubs release" do
      payment = mollie_pay_payments(:acme_authorized)

      stub_mollie_payment_release_authorization do
        assert_equal true, @org.mollie_release_authorization(payment)
      end
    end

    test "stub_mollie_payment_release_authorization accepts a non-authorized status" do
      payment = mollie_pay_payments(:acme_authorized)

      stub_mollie_payment_release_authorization(status: "paid") do
        assert_raises(MolliePay::PaymentNotAuthorized) { @org.mollie_release_authorization(payment) }
      end
    end

    test "stub_mollie_payment_create stubs payment creation" do
      stub_mollie_payment_create do
        payment = @org.mollie_pay_once(amount: BigDecimal("50.00"), description: "Test", redirect_url: "https://example.com/return")

        assert_equal "open", payment.status
        assert payment.checkout_url.present?
      end
    end

    test "stub_mollie_payment_create accepts overrides" do
      stub_mollie_payment_create(id: "tr_custom", status: "open") do
        payment = @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "Custom", redirect_url: "https://example.com/return")

        assert_equal "tr_custom", payment.mollie_id
      end
    end

    test "stub_mollie_customer_and_payment_create stubs both" do
      org = Organization.create!(name: "New", email: "new@test.nl")

      stub_mollie_customer_and_payment_create do
        payment = org.mollie_pay_once(amount: BigDecimal("10.00"), description: "First", redirect_url: "https://example.com/return")

        assert org.reload.mollie_customer.present?
        assert payment.checkout_url.present?
      end
    end

    test "stub_mollie_subscription_create stubs subscription creation" do
      stub_mollie_subscription_create do
        subscription = @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Monthly")

        assert_equal "active", subscription.status
      end
    end

    test "stub_mollie_subscription_cancel stubs cancellation" do
      stub_mollie_subscription_cancel do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", mollie_pay_subscriptions(:acme_monthly).reload.status
    end

    test "stub_mollie_refund_create stubs refund creation" do
      payment = mollie_pay_payments(:acme_oneoff)

      stub_mollie_refund_create do
        refund = @org.mollie_refund(payment)

        assert_equal "queued", refund.status
      end
    end

    test "stub_mollie_refund_cancel stubs refund cancellation" do
      refund = mollie_pay_refunds(:acme_refund)

      stub_mollie_refund_cancel do
        @org.mollie_cancel_refund(refund)
      end

      assert_equal "canceled", refund.reload.status

      refund.update_columns(status: "pending")
      stub_mollie_refund_cancel(status: "pending") do
        @org.mollie_cancel_refund(refund)
      end

      assert_equal "canceled", refund.reload.status
    end

    test "stub_mollie_refund_cancel accepts a non-cancelable status" do
      refund = mollie_pay_refunds(:acme_refund)

      stub_mollie_refund_cancel(status: "processing") do
        assert_raises(MolliePay::RefundNotCancelable) { @org.mollie_cancel_refund(refund) }
      end
    end

    # ── WebMock-based API stubs ──────────────────────────────────────

    test "webmock_mollie_payment_create exercises full SDK pipeline" do
      webmock_mollie_payment_create do
        payment = @org.mollie_pay_once(amount: BigDecimal("10.00"), description: "WebMock test", redirect_url: "https://example.com/return")

        assert_equal "tr_test1234AB", payment.mollie_id
        assert_equal "open", payment.status
        assert_equal BigDecimal("10.00"), payment.amount
        assert_equal "https://www.mollie.com/payscreen/select-method/test1234AB", payment.checkout_url
      end
    end

    test "webmock_mollie_payment_create accepts overrides" do
      webmock_mollie_payment_create(id: "tr_custom99", status: "open", amount_value: "50.00") do
        payment = @org.mollie_pay_once(amount: BigDecimal("50.00"), description: "Custom", redirect_url: "https://example.com/return")

        assert_equal "tr_custom99", payment.mollie_id
      end
    end

    test "webmock_mollie_customer_and_payment_create exercises full pipeline" do
      org = Organization.create!(name: "WebMock Org", email: "wm@test.nl")

      webmock_mollie_customer_and_payment_create do
        payment = org.mollie_pay_once(amount: BigDecimal("20.00"), description: "Full pipeline", redirect_url: "https://example.com/return")

        assert_equal "cst_test1234AB", org.reload.mollie_customer.mollie_id
        assert_equal "tr_test1234AB", payment.mollie_id
        assert_equal "https://www.mollie.com/payscreen/select-method/test1234AB", payment.checkout_url
      end
    end

    test "webmock_mollie_subscription_create exercises full pipeline" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      customer_id = @org.mollie_customer.mollie_id

      webmock_mollie_subscription_create(customer_id: customer_id) do
        subscription = @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Monthly")

        assert_equal "sub_test1234AB", subscription.mollie_id
        assert_equal "active", subscription.status
        assert_equal BigDecimal("25.00"), subscription.amount
        assert_equal "1 month", subscription.interval
      end
    end

    test "webmock_mollie_subscription_create hits customer-nested endpoint" do
      mollie_pay_subscriptions(:acme_monthly).update!(status: "canceled", canceled_at: Time.current)
      customer_id = @org.mollie_customer.mollie_id
      expected_url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions"

      webmock_mollie_subscription_create(customer_id: customer_id) do
        @org.mollie_subscribe(amount: BigDecimal("25.00"), interval: "1 month", description: "Endpoint test")
        assert_requested :post, expected_url
      end
    end

    test "webmock_mollie_subscription_cancel exercises full pipeline" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = @org.mollie_customer.mollie_id

      webmock_mollie_subscription_cancel(customer_id: customer_id, subscription_id: subscription.mollie_id) do
        @org.mollie_cancel_subscription
      end

      assert_equal "canceled", subscription.reload.status
    end

    test "webmock_mollie_subscription_cancel hits customer-nested endpoint" do
      subscription = mollie_pay_subscriptions(:acme_monthly)
      customer_id = @org.mollie_customer.mollie_id
      expected_url = "#{MOLLIE_API_BASE}/customers/#{customer_id}/subscriptions/#{subscription.mollie_id}"

      webmock_mollie_subscription_cancel(customer_id: customer_id, subscription_id: subscription.mollie_id) do
        @org.mollie_cancel_subscription
        assert_requested :delete, expected_url
      end
    end

    test "webmock_mollie_refund_create exercises full pipeline" do
      payment = mollie_pay_payments(:acme_oneoff)

      webmock_mollie_refund_create do
        refund = @org.mollie_refund(payment)

        assert_equal "re_test1234AB", refund.mollie_id
        assert_equal "queued", refund.status
      end
    end

    test "mollie_refund creates the refund through the payment refunds endpoint" do
      payment = mollie_pay_payments(:acme_oneoff)

      webmock_mollie_refund_create(payment_id: payment.mollie_id) do
        @org.mollie_refund(payment)

        assert_requested :post, "#{MOLLIE_API_BASE}/payments/#{payment.mollie_id}/refunds"
      end
    end

    test "webmock_mollie_payment_get loads an alternate fixture" do
      customer = mollie_pay_customers(:acme)

      webmock_mollie_payment_get("tr_billink_fx", fixture: "payment_billink", customer_id: customer.mollie_id) do
        mollie_payment = Mollie::Payment.get("tr_billink_fx")

        assert_equal "billink", mollie_payment.method
        assert_equal "authorized", mollie_payment.status
        assert_kind_of Mollie::Payment::Line, mollie_payment.lines.first
        assert_equal "manual", mollie_payment.attributes["capture_mode"]
      end
    end

    test "webmock_mollie_payment_get stubs GET for webhook processing" do
      customer = mollie_pay_customers(:acme)

      webmock_mollie_payment_get("tr_webhook123", status: "paid", customer_id: customer.mollie_id) do
        mollie_payment = Mollie::Payment.get("tr_webhook123")

        assert_equal "tr_webhook123", mollie_payment.id
        assert_equal "paid", mollie_payment.status
      end
    end

    # ── Fake builders ────────────────────────────────────────────────

    test "fake_mollie_payment generates unique IDs" do
      a = fake_mollie_payment
      b = fake_mollie_payment

      assert a.id.start_with?("tr_test")
      assert b.id.start_with?("tr_test")
      assert_not_equal a.id, b.id
    end

    test "fake_mollie_payment builds checkout_url from ID" do
      response = fake_mollie_payment(id: "tr_abc")
      assert_equal "https://www.mollie.com/payscreen/select-method/tr_abc", response.checkout_url
    end

    test "fake_mollie_customer generates unique IDs" do
      a = fake_mollie_customer
      b = fake_mollie_customer

      assert a.id.start_with?("cst_test")
      assert_not_equal a.id, b.id
    end

    test "fake_mollie_subscription defaults to active" do
      response = fake_mollie_subscription
      assert_equal "active", response.status
    end

    test "fake_mollie_refund defaults to queued" do
      response = fake_mollie_refund
      assert_equal "queued", response.status
    end

    test "mollie_fixture rewrites subscription _links from id and customer_id and preserves explicit _links overrides" do
      rewritten = JSON.parse(mollie_fixture("subscription", id: "sub_acme123", customer_id: "cst_acme123"))

      assert_equal "https://api.mollie.com/v2/customers/cst_acme123/subscriptions/sub_acme123",
                   rewritten.dig("_links", "self", "href")
      assert_equal "https://api.mollie.com/v2/customers/cst_acme123",
                   rewritten.dig("_links", "customer", "href")
      assert_equal "https://api.mollie.com/v2/customers/cst_acme123/subscriptions/sub_acme123/payments",
                   rewritten.dig("_links", "payments", "href")

      custom_links = { "self" => { "href" => "https://example.test/custom", "type" => "application/hal+json" } }
      overridden = JSON.parse(mollie_fixture("subscription", id: "sub_acme123", customer_id: "cst_acme123", _links: custom_links))

      assert_equal custom_links, overridden["_links"]
      assert_not overridden.key?("Links")
    end
  end
end
