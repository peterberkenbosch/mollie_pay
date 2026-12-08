require "test_helper"

class MolliePay::SalesInvoicesTest < ActiveSupport::TestCase
  test "create_sales_invoice passes correct params to SDK" do
    received_data = nil
    received_options = nil
    fake_create = ->(data, options) { received_data = data; received_options = options; fake_invoice }

    Mollie::SalesInvoice.stub(:create, fake_create) do
      MolliePay.create_sales_invoice(
        status: "issued",
        recipient: { type: "consumer", given_name: "Jane", family_name: "Doe", email: "jane@example.com" },
        lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
        email_details: { subject: "Your invoice", body: "Please pay" }
      )
    end

    assert_equal "issued", received_data[:status]
    assert_equal({ type: "consumer", givenName: "Jane", familyName: "Doe", email: "jane@example.com" }, received_data[:recipient])
    assert_equal "Pro plan", received_data[:lines].first[:description]
    assert_equal({ subject: "Your invoice", body: "Please pay" }, received_data[:emailDetails])
    assert received_options[:idempotency_key].present?
  end

  test "create_sales_invoice converts line item unit_price to Mollie format" do
    received_data = nil
    fake_create = ->(data, _options) { received_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:create, fake_create) do
      MolliePay.create_sales_invoice(
        status: "draft",
        recipient: { type: "consumer", given_name: "Jane" },
        lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ]
      )
    end

    line = received_data[:lines].first
    assert_equal({ currency: "EUR", value: "89.00" }, line[:unitPrice])
  end

  test "create_sales_invoice passes hash unit_price as-is" do
    received_data = nil
    fake_create = ->(data, _options) { received_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:create, fake_create) do
      MolliePay.create_sales_invoice(
        status: "draft",
        recipient: { type: "consumer", given_name: "Jane" },
        lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: { currency: "EUR", value: "89.00" } } ]
      )
    end

    line = received_data[:lines].first
    assert_equal({ currency: "EUR", value: "89.00" }, line[:unitPrice])
  end

  test "create_sales_invoice camelizes recipient keys" do
    received_data = nil
    fake_create = ->(data, _options) { received_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:create, fake_create) do
      MolliePay.create_sales_invoice(
        status: "draft",
        recipient: {
          type: "business",
          organization_name: "Acme B.V.",
          vat_number: "NL123456789B01",
          street_and_number: "Keizersgracht 126",
          postal_code: "1015 CX",
          city: "Amsterdam",
          country: "NL"
        },
        lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ]
      )
    end

    recipient = received_data[:recipient]
    assert_equal "business", recipient[:type]
    assert_equal "Acme B.V.", recipient[:organizationName]
    assert_equal "NL123456789B01", recipient[:vatNumber]
    assert_equal "Keizersgracht 126", recipient[:streetAndNumber]
    assert_equal "1015 CX", recipient[:postalCode]
  end

  test "create_sales_invoice forwards payment_details and payment_term" do
    received_data = nil
    fake_create = ->(data, _options) { received_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:create, fake_create) do
      MolliePay.create_sales_invoice(
        status: "paid",
        recipient: { type: "consumer", given_name: "Jane" },
        lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
        payment_term: "30 days",
        payment_details: { source: "manual" }
      )
    end

    assert_equal "30 days", received_data[:paymentTerm]
    assert_equal({ source: "manual" }, received_data[:paymentDetails])
  end

  test "create_sales_invoice sends caller-supplied idempotency_key in header and omits it from JSON body" do
    url = "#{MOLLIE_API_BASE}/sales-invoices"
    captured_request = nil
    stub_request(:post, url).to_return do |request|
      captured_request = request
      { status: 201, body: mollie_fixture("sales_invoice", id: "invoice_idem1", status: "issued"), headers: { "Content-Type" => "application/hal+json" } }
    end

    invoice = MolliePay.create_sales_invoice(
      status: "issued",
      recipient: { type: "consumer", given_name: "Jane", family_name: "Doe", email: "jane@example.com" },
      lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
      idempotency_key: "sub-inv-tr_123"
    )

    assert_instance_of Mollie::SalesInvoice, invoice
    assert_equal "invoice_idem1", invoice.id
    assert_equal "sub-inv-tr_123", captured_request.headers["Idempotency-Key"]
    parsed_body = JSON.parse(captured_request.body)
    refute parsed_body.key?("idempotencyKey")
    refute parsed_body.key?("idempotency_key")
    assert_requested :post, url, times: 1
  end

  test "create_sales_invoice signs caller-supplied idempotency_key when request signing is configured" do
    key = OpenSSL::PKey.generate_key("ED25519")
    public_key = OpenSSL::PKey.read(key.public_to_pem)
    MolliePay.configuration.request_signing_key = key.private_to_pem

    url = "#{MOLLIE_API_BASE}/sales-invoices"
    signed_request = nil
    stub_request(:post, url).to_return do |request|
      signed_request = request
      { status: 201, body: mollie_fixture("sales_invoice", id: "invoice_signed1", status: "issued"), headers: { "Content-Type" => "application/hal+json" } }
    end

    MolliePay.create_sales_invoice(
      status: "issued",
      recipient: { type: "consumer", given_name: "Jane", family_name: "Doe", email: "jane@example.com" },
      lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
      idempotency_key: "sub-inv-tr_123"
    )

    assert_equal "sub-inv-tr_123", signed_request.headers["Idempotency-Key"]
    payload = [
      "post", "/v2/sales-invoices", "", signed_request.headers["X-Client-Signed-At"],
      "sub-inv-tr_123", Digest::SHA256.hexdigest(signed_request.body)
    ].join("\n")
    assert public_key.verify(nil, Base64.strict_decode64(signed_request.headers["X-Client-Signature"]), payload)
  ensure
    MolliePay.configuration.request_signing_key = nil
  end

  test "create_sales_invoice generates a UUIDv4 Idempotency-Key when omitted or nil" do
    url = "#{MOLLIE_API_BASE}/sales-invoices"
    uuid_v4 = /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

    [ {}, { idempotency_key: nil } ].each do |extra_args|
      captured_request = nil
      stub_request(:post, url).to_return do |request|
        captured_request = request
        { status: 201, body: mollie_fixture("sales_invoice", id: "invoice_uuid1"), headers: { "Content-Type" => "application/hal+json" } }
      end

      MolliePay.create_sales_invoice(
        status: "draft",
        recipient: { type: "consumer", given_name: "Jane" },
        lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
        **extra_args
      )

      assert_match uuid_v4, captured_request.headers["Idempotency-Key"].to_s
      parsed_body = JSON.parse(captured_request.body)
      refute parsed_body.key?("idempotencyKey")
      refute parsed_body.key?("idempotency_key")
    ensure
      WebMock.reset!
    end
  end

  test "create_sales_invoice rejects blank, control-character, or non-String idempotency_key before any HTTP request" do
    [ "", "   ", "key\r\nX-Injected: 1", "key\nline2", "key\0nul", false, 123, :sym ].each do |invalid_key|
      assert_raises(ArgumentError) do
        MolliePay.create_sales_invoice(
          status: "draft",
          recipient: { type: "consumer", given_name: "Jane" },
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
          idempotency_key: invalid_key
        )
      end
    end

    assert_not_requested :any, %r{\Ahttps?://}
  end

  test "create_sales_invoice rejects string-keyed idempotency_key options before any HTTP request" do
    [
      { "idempotency_key" => "sub-inv-1" },
      { "idempotency_key" => nil },
      ActiveSupport::HashWithIndifferentAccess.new("idempotency_key" => "sub-inv-1", "memo" => "Monthly")
    ].each do |string_keyed_options|
      assert_raises(ArgumentError) do
        MolliePay.create_sales_invoice(
          status: "draft",
          recipient: { type: "consumer", given_name: "Jane" },
          lines: [ { description: "Item", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("10.00") } ],
          **string_keyed_options
        )
      end
    end

    assert_not_requested :any, %r{\Ahttps?://}
  end

  test "sales_invoice delegates to Mollie::SalesInvoice.get" do
    called_with_id = nil
    fake_get = ->(id) { called_with_id = id; fake_invoice }

    Mollie::SalesInvoice.stub(:get, fake_get) do
      MolliePay.sales_invoice("invoice_abc123")
    end

    assert_equal "invoice_abc123", called_with_id
  end

  test "sales_invoices fetches GET /v2/sales-invoices and parses _embedded.invoices" do
    url = "#{MOLLIE_API_BASE}/sales-invoices"
    item = JSON.parse(mollie_fixture("sales_invoice", id: "invoice_list1", status: "paid"))
    body = {
      "count" => 1,
      "_embedded" => { "invoices" => [ item ] },
      "_links" => {
        "self" => { "href" => "#{url}?limit=10", "type" => "application/hal+json" },
        "previous" => nil,
        "next" => nil
      }
    }.to_json

    stub_request(:get, url).with(query: { "limit" => "10" }).to_return(
      status:  200,
      body:    body,
      headers: { "Content-Type" => "application/hal+json" }
    )

    result = MolliePay.sales_invoices(limit: 10)

    assert_instance_of Mollie::List, result
    assert_equal 1, result.size
    assert_instance_of Mollie::SalesInvoice, result.first
    assert_equal "invoice_list1", result.first.id
    assert_equal "paid", result.first.status
    assert_requested :get, url, query: { "limit" => "10" }, times: 1
  end

  test "update_sales_invoice delegates to Mollie::SalesInvoice.update" do
    called_with_id = nil
    called_with_data = nil
    fake_update = ->(id, data) { called_with_id = id; called_with_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:update, fake_update) do
      MolliePay.update_sales_invoice("invoice_abc123", memo: "Updated", payment_term: "14 days")
    end

    assert_equal "invoice_abc123", called_with_id
    assert_equal "Updated", called_with_data[:memo]
    assert_equal "14 days", called_with_data[:paymentTerm]
  end

  test "update_sales_invoice camelizes nested recipient" do
    called_with_data = nil
    fake_update = ->(_id, data) { called_with_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:update, fake_update) do
      MolliePay.update_sales_invoice("invoice_abc123",
        recipient: { given_name: "Updated Jane" }
      )
    end

    assert_equal "Updated Jane", called_with_data[:recipient][:givenName]
  end

  test "update_sales_invoice converts line item unit_price" do
    called_with_data = nil
    fake_update = ->(_id, data) { called_with_data = data; fake_invoice }

    Mollie::SalesInvoice.stub(:update, fake_update) do
      MolliePay.update_sales_invoice("invoice_abc123",
        lines: [ { description: "New item", quantity: 2, vat_rate: "21.00", unit_price: BigDecimal("50.00") } ]
      )
    end

    line = called_with_data[:lines].first
    assert_equal({ currency: "EUR", value: "50.00" }, line[:unitPrice])
  end

  test "delete_sales_invoice delegates to Mollie::SalesInvoice.delete" do
    called_with_id = nil
    fake_delete = ->(id) { called_with_id = id; nil }

    Mollie::SalesInvoice.stub(:delete, fake_delete) do
      MolliePay.delete_sales_invoice("invoice_abc123")
    end

    assert_equal "invoice_abc123", called_with_id
  end

  private

    def fake_invoice
      OpenStruct.new(id: "invoice_abc123", status: "draft")
    end
end
