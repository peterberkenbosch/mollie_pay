require "test_helper"

class MolliePay::ConfigurationTest < ActiveSupport::TestCase
  test "payment_id_from_redirect_url extracts the UUID built by redirect_url_for" do
    config = MolliePay::Configuration.new
    config.host = "https://example.com/"
    config.default_redirect_path = "/payments/:id"

    id = SecureRandom.uuid_v7
    url = config.redirect_url_for(OpenStruct.new(id: id))

    assert_equal "https://example.com/payments/#{id}", url
    assert_equal id, config.payment_id_from_redirect_url(url)
  end

  test "payment_id_from_redirect_url handles query params and repeated placeholders" do
    config = MolliePay::Configuration.new
    config.host = "https://example.com"
    config.default_redirect_path = "/checkout/return?payment_id=:id&ref=:id"

    id = SecureRandom.uuid_v7
    other_id = SecureRandom.uuid_v7

    assert_equal id, config.payment_id_from_redirect_url("https://example.com/checkout/return?payment_id=#{id}&ref=#{id}")
    assert_nil config.payment_id_from_redirect_url("https://example.com/checkout/return?payment_id=#{id}&ref=#{other_id}")
  end

  test "payment_id_from_redirect_url returns nil for non-matching hosts, non-UUIDs, or missing placeholders" do
    config = MolliePay::Configuration.new
    config.host = "https://example.com"
    config.default_redirect_path = "/payments/:id"
    id = SecureRandom.uuid_v7

    assert_nil config.payment_id_from_redirect_url(nil)
    assert_nil config.payment_id_from_redirect_url("https://other.example/payments/#{id}")
    assert_nil config.payment_id_from_redirect_url("https://example.com/payments/not-a-uuid")
    assert_nil config.payment_id_from_redirect_url("https://example.com/payments/#{id}/extra")

    config.default_redirect_path = "/thank-you"
    assert_nil config.payment_id_from_redirect_url("https://example.com/thank-you")

    config.default_redirect_path = nil
    assert_nil config.payment_id_from_redirect_url("https://example.com/payments/#{id}")
  end
end
