require "test_helper"

class MolliePay::ListOperationsTest < ActiveSupport::TestCase
  test "list wrappers hit Mollie v2 list endpoints, return typed Mollie::List items, and leave local records untouched" do
    cases = [
      [ :payments,      "payments",      Mollie::Payment,      MolliePay::Payment,      JSON.parse(mollie_fixture("payment", id: "tr_list1")) ],
      [ :refunds,       "refunds",       Mollie::Refund,       MolliePay::Refund,       JSON.parse(mollie_fixture("refund", id: "re_list1")) ],
      [ :chargebacks,   "chargebacks",   Mollie::Chargeback,   MolliePay::Chargeback,   chargeback_item_hash(id: "chb_list1") ],
      [ :subscriptions, "subscriptions", Mollie::Subscription, MolliePay::Subscription, JSON.parse(mollie_fixture("subscription", id: "sub_list1")) ]
    ]

    cases.each do |method_name, resource, sdk_class, model_class, item|
      url = "#{MOLLIE_API_BASE}/#{resource}"
      stub_request(:get, url).to_return(
        status:  200,
        body:    list_envelope(resource, [ item ]).to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      result = assert_no_difference -> { model_class.count } do
        MolliePay.public_send(method_name)
      end

      assert_instance_of Mollie::List, result
      assert_equal 1, result.size
      assert_instance_of sdk_class, result.first
      assert_equal item["id"], result.first.id
      assert_requested :get, url, times: 1
    ensure
      WebMock.reset!
    end
  end

  test "list wrappers forward per-endpoint query options with camelized keys" do
    cases = [
      [
        :payments, "payments",
        { from: "tr_abc", limit: 25, sort: "desc", profile_id: "pfl_123" },
        { "from" => "tr_abc", "limit" => "25", "sort" => "desc", "profileId" => "pfl_123" }
      ],
      [
        :refunds, "refunds",
        { from: "re_abc", limit: 10, sort: "asc", embed: "payment", profile_id: "pfl_123" },
        { "from" => "re_abc", "limit" => "10", "sort" => "asc", "embed" => "payment", "profileId" => "pfl_123" }
      ],
      [
        :chargebacks, "chargebacks",
        { from: "chb_abc", limit: 15, sort: "desc", embed: "payment", profile_id: "pfl_123" },
        { "from" => "chb_abc", "limit" => "15", "sort" => "desc", "embed" => "payment", "profileId" => "pfl_123" }
      ],
      [
        :subscriptions, "subscriptions",
        { from: "sub_abc", limit: 20, profile_id: "pfl_123" },
        { "from" => "sub_abc", "limit" => "20", "profileId" => "pfl_123" }
      ]
    ]

    cases.each do |method_name, resource, options, expected_query|
      url = "#{MOLLIE_API_BASE}/#{resource}"
      stub_request(:get, url).with(query: expected_query).to_return(
        status:  200,
        body:    list_envelope(resource, []).to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      result = MolliePay.public_send(method_name, **options)

      assert_instance_of Mollie::List, result
      assert_requested :get, url, query: expected_query, times: 1
    ensure
      WebMock.reset!
    end
  end

  test "list wrappers omit nil options, preserve false values, and do not mutate caller options hashes" do
    %i[ payments refunds chargebacks subscriptions ].each do |method_name|
      url = "#{MOLLIE_API_BASE}/#{method_name}"
      caller_options = { from: nil, limit: 10, testmode: false }

      stub_request(:get, url).with(query: { "limit" => "10", "testmode" => "false" }).to_return(
        status:  200,
        body:    list_envelope(method_name.to_s, []).to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      MolliePay.public_send(method_name, **caller_options)

      assert_equal({ from: nil, limit: 10, testmode: false }, caller_options)
      assert_requested :get, url, query: { "limit" => "10", "testmode" => "false" }, times: 1
    ensure
      WebMock.reset!
    end
  end

  test "list wrappers reject SDK client-override keys before issuing any HTTP request" do
    %i[ payments refunds chargebacks subscriptions ].each do |method_name|
      [
        { api_endpoint: "https://attacker.example" },
        { api_endpoint: nil },
        { "api_endpoint" => "https://attacker.example" },
        { "api_endpoint" => nil },
        { api_key: "live_other_key" },
        { api_key: nil },
        { "api_key" => "live_other_key" },
        { "api_key" => nil },
        ActiveSupport::HashWithIndifferentAccess.new("api_endpoint" => "https://attacker.example"),
        ActiveSupport::HashWithIndifferentAccess.new("api_key" => "live_other_key")
      ].each do |forbidden_options|
        error = assert_raises(ArgumentError) do
          MolliePay.public_send(method_name, limit: 10, **forbidden_options)
        end

        assert_match(/api_endpoint|api_key/, error.message)
      end
    end

    assert_not_requested :any, %r{\Ahttps?://}
  end

  test "returned Mollie::List paginates via next when a next link is present" do
    page1_url = "#{MOLLIE_API_BASE}/payments"
    next_href = "#{MOLLIE_API_BASE}/payments?from=tr_page2&limit=1"

    stub_request(:get, page1_url).with(query: { "limit" => "1" }).to_return(
      status:  200,
      body:    list_envelope("payments", [ JSON.parse(mollie_fixture("payment", id: "tr_page1")) ], next_href: next_href).to_json,
      headers: { "Content-Type" => "application/hal+json" }
    )
    stub_request(:get, page1_url).with(query: { "from" => "tr_page2", "limit" => "1" }).to_return(
      status:  200,
      body:    list_envelope("payments", [ JSON.parse(mollie_fixture("payment", id: "tr_page2")) ], next_href: nil).to_json,
      headers: { "Content-Type" => "application/hal+json" }
    )

    page1 = MolliePay.payments(limit: 1)

    assert_equal [ "tr_page1" ], page1.map(&:id)
    assert page1.links&.dig("next", "href").present?

    page2 = page1.next

    assert_instance_of Mollie::List, page2
    assert_equal [ "tr_page2" ], page2.map(&:id)
    assert_nil page2.links&.dig("next", "href")
    assert_requested :get, page1_url, query: { "limit" => "1" }, times: 1
    assert_requested :get, page1_url, query: { "from" => "tr_page2", "limit" => "1" }, times: 1
  end

  test "empty list response returns an empty Mollie::List and next makes no extra request" do
    url = "#{MOLLIE_API_BASE}/refunds"
    stub_request(:get, url).to_return(
      status:  200,
      body:    list_envelope("refunds", [], next_href: nil).to_json,
      headers: { "Content-Type" => "application/hal+json" }
    )

    list = MolliePay.refunds

    assert_instance_of Mollie::List, list
    assert_equal 0, list.size
    assert_not list.any?
    assert_nil list.links&.dig("next", "href")

    trailing = list.next

    assert_instance_of Mollie::List, trailing
    assert_equal 0, trailing.size
    assert_requested :get, url, times: 1
  end

  test "list wrappers propagate Mollie HTTP errors as Mollie::RequestError" do
    url = "#{MOLLIE_API_BASE}/payments"

    [
      [ 422, "Unprocessable Entity", "Invalid limit parameter" ],
      [ 401, "Unauthorized Request", "Missing authentication, or failed to authenticate" ]
    ].each do |http_status, title, detail|
      stub_request(:get, url).to_return(
        status:  http_status,
        body:    { status: http_status, title: title, detail: detail }.to_json,
        headers: { "Content-Type" => "application/hal+json" }
      )

      error = assert_raises(Mollie::RequestError) do
        MolliePay.payments
      end

      assert_equal http_status, error.status
    ensure
      WebMock.reset!
    end
  end

  private

    def list_envelope(resource, items, next_href: nil)
      {
        "count" => items.size,
        "_embedded" => { resource => items },
        "_links" => {
          "self" => { "href" => "#{MOLLIE_API_BASE}/#{resource}", "type" => "application/hal+json" },
          "previous" => nil,
          "next" => next_href ? { "href" => next_href, "type" => "application/hal+json" } : nil,
          "documentation" => { "href" => "https://docs.mollie.com/reference/list-#{resource}", "type" => "text/html" }
        }
      }
    end

    def chargeback_item_hash(id:)
      fixture = JSON.parse(mollie_fixture("payment_with_chargebacks"))
      fixture.dig("_embedded", "chargebacks").first.merge("id" => id)
    end
end
