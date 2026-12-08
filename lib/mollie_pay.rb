require "mollie-api-ruby"
require "mollie/sales_invoice"
require "mollie_pay/version"
require "mollie_pay/errors"
require "mollie_pay/configuration"
require "mollie_pay/webhook_signature"
require "mollie_pay/request_signature"
require "mollie_pay/engine"

module MolliePay
  PAYMENT_LINE_MONEY_FIELDS = %i[ unitPrice totalAmount vatAmount discountAmount ].freeze
  private_constant :PAYMENT_LINE_MONEY_FIELDS

  FORBIDDEN_LIST_OPTIONS = %i[ api_endpoint api_key ].freeze
  private_constant :FORBIDDEN_LIST_OPTIONS

  # Currencies Mollie expects without decimals ("1000", not "1000.00").
  ZERO_DECIMAL_CURRENCIES = %w[ ISK JPY ].freeze

  # Money is a decimal(15,4) column and a BigDecimal in Ruby. SQLite keeps a
  # decimal as a REAL, exact to fifteen significant digits, so amounts stop at
  # a hundred million: four digits below the edge, which leaves room for sums.
  MAX_AMOUNT  = BigDecimal("100_000_000")
  MONEY_SCALE = 4

  # Convert an exact amount to Mollie's wire format { currency:, value: "10.00" }.
  # This is the one place an amount is rounded: half up, to the currency's
  # minor unit, in BigDecimal and never through a Float.
  #
  #   MolliePay.mollie_amount(BigDecimal("10.125"))            # => { currency: "EUR", value: "10.13" }
  #   MolliePay.mollie_amount(BigDecimal("1000"), currency: "JPY") # => { currency: "JPY", value: "1000" }
  #
  def self.mollie_amount(amount, currency: configuration.currency)
    decimal = BigDecimal(amount.to_s)
    raise InvalidAmount, "#{amount} is not an amount Mollie can take" unless amount_within_precision?(decimal)

    places = ZERO_DECIMAL_CURRENCIES.include?(currency) ? 0 : 2
    rounded = decimal.round(places, BigDecimal::ROUND_HALF_UP)
    rounded = BigDecimal("0") if rounded.zero?
    whole, fraction = rounded.to_s("F").split(".")

    { currency: currency, value: places.zero? ? whole : "#{whole}.#{fraction.ljust(places, "0")}" }
  end

  def self.amount_within_precision?(decimal)
    decimal.finite? && decimal.abs <= MAX_AMOUNT && decimal.scale <= MONEY_SCALE
  end

  # List enabled payment methods. Optionally filter by amount and currency.
  # Returns Mollie SDK objects directly (Mollie::List of Mollie::Method).
  #
  #   MolliePay.payment_methods
  #   MolliePay.payment_methods(amount: BigDecimal("10.00"), locale: "nl_NL")
  #   MolliePay.payment_methods(amount: BigDecimal("10.00"), currency: "EUR", include: "pricing")
  #
  def self.payment_methods(amount: nil, currency: nil, locale: nil, **options)
    params = options
    if amount
      params[:amount] = mollie_amount(amount, currency: currency || configuration.currency)
    end
    params[:locale] = locale if locale
    Mollie::Method.all(params)
  end

  # Get a single payment method by its ID.
  # Returns a Mollie::Method object.
  #
  #   MolliePay.payment_method("ideal")
  #   MolliePay.payment_method("creditcard", locale: "nl_NL")
  #
  def self.payment_method(id, **options)
    Mollie::Method.get(id, options)
  end

  # List payments across the Mollie account. Read-only live API call — returns
  # a Mollie::List of Mollie::Payment objects without touching local records.
  #
  #   MolliePay.payments(limit: 25, sort: "desc")
  #
  def self.payments(**options)
    Mollie::Payment.all(list_options(options))
  end

  # List refunds across the Mollie account. Read-only live API call — returns
  # a Mollie::List of Mollie::Refund objects without touching local records.
  #
  #   MolliePay.refunds(limit: 25)
  #
  def self.refunds(**options)
    Mollie::Refund.all(list_options(options))
  end

  # List chargebacks across the Mollie account. Read-only live API call — returns
  # a Mollie::List of Mollie::Chargeback objects without touching local records.
  #
  #   MolliePay.chargebacks(limit: 25)
  #
  def self.chargebacks(**options)
    Mollie::Chargeback.all(list_options(options))
  end

  # List subscriptions across the Mollie account. Read-only live API call —
  # returns a Mollie::List of Mollie::Subscription objects without touching
  # local records.
  #
  #   MolliePay.subscriptions(limit: 25)
  #
  def self.subscriptions(**options)
    Mollie::Subscription.all(list_options(options))
  end

  # Create a sales invoice on Mollie (beta).
  # Accepts snake_case Ruby hashes; keys are camelized before sending.
  # Line item unit_price accepts a BigDecimal and is converted to Mollie format.
  #
  # Pass an optional +idempotency_key:+ (non-blank String) to make retries safe
  # after timeouts or crashes. When omitted or +nil+, a fresh +SecureRandom.uuid+
  # is generated and sent in the +Idempotency-Key+ HTTP header (never in the
  # JSON body). Passing a blank or non-String +idempotency_key:+, or a string
  # key +"idempotency_key"+ in +**options+, raises +ArgumentError+ before any
  # HTTP request is made.
  #
  # Derive keys from an immutable, tenant-scoped operation identifier (such as
  # customer or billable ID plus payment or order ID) rather than hashing
  # mutable fields or forwarding unscoped end-user headers, and pass stable
  # snapshotted parameters on retry. Mollie caches idempotency keys across the
  # API key for 1 hour (+POST /v2/sales-invoices+ sends no +customerId+).
  # Mollie errors propagate as +Mollie::RequestError+: +400 Bad Request+ on
  # parameter or endpoint mismatch, and +409 Conflict+ on concurrent in-flight
  # duplicates (retryable with backoff, and also returned on sales-invoice
  # parameter mismatches after +422+).
  #
  #   MolliePay.create_sales_invoice(
  #     status: "issued",
  #     recipient: { type: "consumer", given_name: "Jane", family_name: "Doe", email: "jane@example.com" },
  #     lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
  #     email_details: { subject: "Your invoice", body: "Please pay" },
  #     idempotency_key: "sales-invoice-#{customer.id}-#{payment.id}"
  #   )
  #
  def self.create_sales_invoice(status:, recipient:, lines:, idempotency_key: nil, **options)
    resolved_key = resolve_idempotency_key(idempotency_key, options)
    params = deep_camelize_keys(options)
    params[:status] = status
    params[:recipient] = deep_camelize_keys(recipient)
    params[:lines] = lines.map { |line| build_sales_invoice_line(line) }
    Mollie::SalesInvoice.create(params, idempotency_key: resolved_key)
  end

  # Get a single sales invoice by ID.
  #
  #   MolliePay.sales_invoice("invoice_abc123")
  #
  def self.sales_invoice(id)
    Mollie::SalesInvoice.get(id)
  end

  # List all sales invoices. Read-only live API call returning a Mollie::List
  # of Mollie::SalesInvoice objects without touching local records. Mollie
  # enforces a maximum limit of 100 on this endpoint (unlike other list
  # endpoints that allow up to 250).
  #
  #   MolliePay.sales_invoices
  #   MolliePay.sales_invoices(limit: 50)
  #
  def self.sales_invoices(**options)
    Mollie::SalesInvoice.all(options)
  end

  # Update a sales invoice.
  #
  #   MolliePay.update_sales_invoice("invoice_abc123", memo: "Updated memo")
  #
  def self.update_sales_invoice(id, **attrs)
    params = deep_camelize_keys(attrs.except(:recipient, :lines))
    params[:recipient] = deep_camelize_keys(attrs[:recipient]) if attrs[:recipient]
    params[:lines] = attrs[:lines].map { |line| build_sales_invoice_line(line) } if attrs[:lines]
    Mollie::SalesInvoice.update(id, params)
  end

  # Delete a draft sales invoice.
  #
  #   MolliePay.delete_sales_invoice("invoice_abc123")
  #
  def self.delete_sales_invoice(id)
    Mollie::SalesInvoice.delete(id)
  end

  # Build the optional Create Payment parameters for order lines, addresses,
  # capture mode and locale. Accepts snake_case Ruby hashes — keys are
  # camelized before sending. Line money fields (unit_price, total_amount,
  # vat_amount, discount_amount) accept a BigDecimal and are converted to
  # Mollie format; a wire-format hash passes through unchanged.
  # Only the keys that were given appear in the result.
  #
  #   MolliePay.build_payment_params(
  #     capture_mode: "manual",
  #     billing_address: { given_name: "Jan", family_name: "Jansen", street_and_number: "Keizersgracht 126",
  #                        postal_code: "1015 CW", city: "Amsterdam", country: "NL", email: "jan@example.com" },
  #     lines: [{ description: "Widget", quantity: 1, unit_price: BigDecimal("121.00"),
  #               total_amount: BigDecimal("121.00"), vat_rate: "21.00", vat_amount: BigDecimal("21.00") }]
  #   )
  #
  def self.build_payment_params(lines: nil, billing_address: nil, shipping_address: nil, capture_mode: nil, locale: nil)
    params = {}
    params[:captureMode]     = capture_mode                        if capture_mode
    params[:locale]          = locale                              if locale
    params[:billingAddress]  = deep_camelize_keys(billing_address)  if billing_address
    params[:shippingAddress] = deep_camelize_keys(shipping_address) if shipping_address
    params[:lines]           = lines.map { |line| build_payment_line(line) } if lines
    params
  end

  def self.resolve_idempotency_key(idempotency_key, options = {})
    if options.key?("idempotency_key")
      raise ArgumentError, "Pass idempotency_key as a symbol keyword argument, not a string key"
    elsif idempotency_key.nil?
      SecureRandom.uuid
    elsif !idempotency_key.is_a?(String) || idempotency_key.blank?
      raise ArgumentError, "idempotency_key must be a non-blank String"
    elsif idempotency_key.match?(/[\x00-\x1F\x7F]/)
      raise ArgumentError, "idempotency_key must not contain control characters"
    else
      idempotency_key
    end
  end

  def self.list_options(options)
    forbidden = FORBIDDEN_LIST_OPTIONS.select { |key| options.key?(key) || options.key?(key.to_s) }
    if forbidden.any?
      raise ArgumentError, "Unsupported list option(s): #{forbidden.join(", ")}"
    else
      options.compact
    end
  end
  private_class_method :list_options

  def self.build_payment_line(line)
    built = deep_camelize_keys(line)
    PAYMENT_LINE_MONEY_FIELDS.each do |field|
      built[field] = mollie_amount(built[field]) if built[field].is_a?(Numeric)
    end
    built
  end
  private_class_method :build_payment_line

  def self.build_sales_invoice_line(line)
    built = deep_camelize_keys(line)
    if built[:unitPrice].is_a?(Numeric)
      built[:unitPrice] = mollie_amount(built[:unitPrice])
    end
    built
  end
  private_class_method :build_sales_invoice_line

  def self.deep_camelize_keys(hash)
    hash.each_with_object({}) do |(key, value), result|
      camelized_key = Mollie::Util.camelize(key)
      result[camelized_key.to_sym] = if value.is_a?(Hash)
        deep_camelize_keys(value)
      elsif value.is_a?(Array)
        value.map { |v| v.is_a?(Hash) ? deep_camelize_keys(v) : v }
      else
        value
      end
    end
  end
  private_class_method :deep_camelize_keys
end
