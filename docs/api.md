# API Reference

## Data model

| Table | Key columns | Purpose |
|---|---|---|
| `mollie_pay_customers` | `mollie_id`, `owner` (polymorphic) | Links your model to a Mollie customer |
| `mollie_pay_mandates` | `mollie_id`, `status`, `method` | Stored payment methods (SEPA, card, etc.) |
| `mollie_pay_subscriptions` | `mollie_id`, `status`, `amount`, `interval` | Recurring billing agreements |
| `mollie_pay_payments` | `mollie_id`, `status`, `amount`, `sequence_type`, `mandate_id`, `created_at_mollie` | Individual payment records |
| `mollie_pay_refunds` | `mollie_id`, `status`, `amount` | Refunds against payments |
| `mollie_pay_chargebacks` | `mollie_id`, `amount`, `reason` | Chargebacks against payments |
| `mollie_pay_sales_invoices` | `mollie_id`, `status`, `amount`, `invoice_number` | Mollie Sales Invoices |

Only fields needed for business logic and state queries are stored locally.
Display data lives in Mollie and is fetched via `mollie_record`.

### Relationships

```
Owner (your model)
  └── Customer (1:1, polymorphic)
        ├── Payments (1:N)
        │     ├── Refunds (1:N)
        │     └── Chargebacks (1:N)
        ├── Subscriptions (1:N)
        │     └── Payments (1:N, optional)
        ├── Mandates (1:N)
        │     └── Payments (1:N, optional)
        └── Sales Invoices (1:N)
```

### Statuses

| Model | Valid statuses |
|---|---|
| Payment | `open`, `pending`, `authorized`, `paid`, `failed`, `canceled`, `expired` |
| Subscription | `pending`, `active`, `suspended`, `canceled`, `completed` |
| Mandate | `pending`, `valid`, `invalid` |
| Refund | `queued`, `pending`, `processing`, `refunded`, `failed`, `canceled` |
| Sales invoice | `draft`, `issuing`, `issued`, `pending-payment`, `paid`, `overdue`, `payment-reversed`, `cancelled`, `expired`, `failed` |

### Scopes

```ruby
MolliePay::Payment.paid             # status: paid
MolliePay::Payment.failed           # status: failed
MolliePay::Payment.open             # status: open
MolliePay::Payment.authorized       # status: authorized (awaiting capture)
MolliePay::Payment.recurring        # sequence_type: recurring
MolliePay::Payment.first_payments   # sequence_type: first

MolliePay::Subscription.active
MolliePay::Subscription.canceled
MolliePay::Subscription.suspended

MolliePay::Mandate.valid_status
MolliePay::Refund.refunded
MolliePay::Refund.processing
MolliePay::Refund.canceled
```

## Through associations

`mollie_payments`, `mollie_subscriptions`, and `mollie_mandates` are real
`has_many :through` associations — they support full ActiveRecord chaining:

```ruby
org.mollie_subscriptions                 # all subscriptions
org.mollie_subscriptions.active          # active only
org.mollie_payments                      # all payments
org.mollie_payments.paid                 # paid only
org.mollie_payments.recurring            # recurring payments
org.mollie_mandates                      # all mandates
org.mollie_mandates.valid_status         # valid only

# Eager loading for admin views (avoids N+1)
User.includes(mollie_customer: :subscriptions).find_each do |user|
  user.mollie_subscriptions.active       # no extra query
end
```

## Fetching live Mollie data

Every local record exposes `mollie_record`, which fetches the full object from
the Mollie API on demand:

```ruby
subscription.mollie_record.next_payment_date
mandate.mollie_record.details
customer.mollie_record.locale
```

This is a live API call — don't use it in loops or list views.

## Listing resources

List account-wide payments, refunds, chargebacks, and subscriptions directly
from the Mollie API. These are live, read-only calls returning Mollie SDK
`Mollie::List` objects — they do not create or update local database records.

> **Admin and reconciliation use only:** Every method below returns records
> across **all customers** on the Mollie account (including consumer PII, and
> embedded payment details when `embed: "payment"` is used). Do not call these
> in tenant-facing views — use `Billable` associations (`org.mollie_payments`,
> `org.mollie_subscriptions`, etc.) instead. Always allowlist controller
> parameters before forwarding them as keyword options.

```ruby
MolliePay.payments(limit: 25, sort: "desc")
MolliePay.refunds(limit: 25, embed: "payment")
MolliePay.chargebacks(limit: 25, embed: "payment")
MolliePay.subscriptions(limit: 25)
```

### Supported query options

| Method | Supported options |
|---|---|
| `MolliePay.payments` | `from:`, `limit:`, `sort:` (`"asc"` / `"desc"`) |
| `MolliePay.refunds` | `from:`, `limit:`, `sort:`, `embed:` (`"payment"`) |
| `MolliePay.chargebacks` | `from:`, `limit:`, `sort:`, `embed:` (`"payment"`) |
| `MolliePay.subscriptions` | `from:`, `limit:` |

- `profile_id:` and `testmode:` apply only to organization-level credentials
  (OAuth or organization access tokens). Omit them when using standard
  profile-bound `test_*` / `live_*` API keys.
- When passing `embed: "payment"` to `refunds` or `chargebacks`, read the
  embedded payment payload via `item.attributes.dig("_embedded", "payment")`.
  In `mollie-api-ruby`, calling `refund.payment` or `chargeback.payment` ignores
  `_embedded` and fires a separate `GET /v2/payments/:id` request per item.
- `nil`-valued options are omitted before sending (so `from: params[:from]` is
  safe on the first page).
- SDK transport overrides (`api_endpoint:`, `api_key:`) are rejected with
  `ArgumentError`.

### Cursor pagination

Check `page.links&.dig("next", "href").present?` before calling `page.next`:

```ruby
page = MolliePay.payments(limit: 50, sort: "desc")
loop do
  page.each { |payment| ... }
  break unless page.links&.dig("next", "href").present?

  page = page.next
end
```

`Mollie::List` does not implement `#empty?`, so ActiveSupport's `#blank?` is
always `false` and `#present?` is always `true` even when `size == 0`. Use
`page.any?`, `page.size`, or `page.links&.dig("next", "href").present?`
instead, and avoid calling `page.next` twice past the final page (which raises
`NoMethodError` on the sentinel list).

## Amounts

All amounts in MolliePay are exact **`BigDecimal`** (stored in `decimal(15,4)` columns, never cents).

```ruby
payment.amount          # => BigDecimal("25.00")
payment.mollie_amount   # => { currency: "EUR", value: "25.00" } (Mollie wire format)
```

The same methods are available on `Subscription` and `Refund`. Pass amounts to the
public API as `BigDecimal` (e.g. `BigDecimal("25.00")`); conversion to Mollie's wire
format happens only at the API boundary.

## Payment methods

List available payment methods from the Mollie API. These are fetched live —
no local model or migration is involved.

```ruby
MolliePay.payment_methods                                   # all enabled methods
MolliePay.payment_methods(amount: BigDecimal("10.00"))      # filtered by amount
MolliePay.payment_methods(amount: BigDecimal("10.00"), currency: "USD") # with currency override
MolliePay.payment_methods(locale: "nl_NL")                  # localized descriptions
MolliePay.payment_methods(include: "pricing")               # include pricing details

MolliePay.payment_method("ideal")                           # single method details
MolliePay.payment_method("creditcard", locale: "nl_NL")     # with locale
```

A convenience method is available on Billable:

```ruby
organization.mollie_payment_methods(amount: BigDecimal("25.00"), locale: "nl_NL")
```

Both return Mollie SDK objects (`Mollie::Method`) with `id`, `description`,
`minimum_amount`, `maximum_amount`, `image`, and `status`.

### Caching

Payment methods rarely change. Cache them in your host app to avoid hitting
the Mollie API on every checkout page load:

```ruby
# app/models/organization.rb
def available_payment_methods(amount: nil)
  cache_key = ["mollie_payment_methods", amount, MolliePay.configuration.currency]
  Rails.cache.fetch(cache_key, expires_in: 1.hour) do
    mollie_payment_methods(amount: amount).map do |method|
      {
        id:          method.id,
        description: method.description,
        image:       method.image["svg"],
        status:      method.status
      }
    end
  end
end
```

> **Important:** Cache the serialized data (hashes/arrays), not the
> `Mollie::Method` objects themselves. SDK objects hold network references
> and are not safe for cache serialization.

**Cache invalidation tips:**

- Use `expires_in: 1.hour` — methods change infrequently, but Mollie can
  enable/disable methods at any time
- Include `amount` in the cache key if you filter by amount, since different
  amounts may yield different available methods
- Bust the cache manually when you change payment method settings in the
  Mollie dashboard: `Rails.cache.delete_matched("mollie_payment_methods*")`

## Pay later with Billink

[Billink](https://docs.mollie.com/docs/billink) is a buy-now-pay-later method
on Mollie's Payments API. The consumer receives the order first and pays
Billink within 14 days of capture; Mollie settles to you regardless.

Constraints from Mollie's documentation:

- Beta. Mollie must activate Billink on your account (contact support or your
  account manager). Code support alone does not enable it.
- EUR only, consumers in NL, BE and DE, merchants in NL and BE.
- Amount between 0.01 and 2,500.00.
- Manual capture only: the payment is **authorized** first, you capture it after
  shipping. The authorization expires after 28 days; an uncaptured payment then
  becomes `expired`.
- Full capture only. Full and partial refunds after capture.
- No recurring payments, so only `mollie_pay_once` applies.

### Creating the payment

`mollie_pay_once` accepts five optional arguments for pay-later methods:

```ruby
payment = organization.mollie_pay_once(
  amount: BigDecimal("121.00"), description: "Order 1001",
  redirect_url: "https://yourapp.com/orders/1001",
  method: "billink",
  capture_mode: "manual",   # required by Billink; the engine does not infer it
  locale: "nl_NL",          # optional, recommended by Mollie
  billing_address: {        # required by Billink
    given_name: "Jan", family_name: "Jansen",
    street_and_number: "Keizersgracht 126", postal_code: "1015 CW",
    city: "Amsterdam", country: "NL", email: "jan@example.com"
  },
  shipping_address: { ... }, # optional, same fields
  lines: [                  # required by Billink
    {
      description: "Widget",
      quantity: 1,
      unit_price: BigDecimal("121.00"),
      total_amount: BigDecimal("121.00"),
      vat_rate: "21.00",
      vat_amount: BigDecimal("21.00"),
      type: "physical"      # optional: physical, digital, shipping_fee, discount, ...
    }
  ]
)
```

Lines and addresses are snake_case Ruby hashes; the engine camelizes the keys
and converts the money fields `unit_price`, `total_amount`, `vat_amount` and
`discount_amount` from `BigDecimal` to Mollie's wire format. The engine does
not derive totals. Apply Mollie's formulas yourself:

- `total_amount = unit_price × quantity − discount_amount`
- `vat_amount = total_amount × vat_rate / (100 + vat_rate)`, rounded to two decimals
- the `total_amount` of all lines must equal the payment `amount`

Mollie rejects a mismatch with a 422; the local payment record is rolled back.

The conversion is also available directly as
`MolliePay.build_payment_params(lines:, billing_address:, shipping_address:, capture_mode:, locale:)`,
which returns the camelized hash the engine sends.

### Lifecycle

```
open → authorized → (mollie_capture)             → paid      on_mollie_payment_authorized, on_mollie_payment_paid
open → authorized → (mollie_release_authorization) → canceled  on_mollie_payment_canceled
open → authorized → (no capture within 28 days)  → expired   on_mollie_payment_expired
open → canceled / failed / expired                            consumer abandoned or was rejected
```

Every local state change arrives through the normal payment webhook. The two
operations below only ask Mollie to act; they never write local state.

### Capturing

```ruby
organization.mollie_capture(payment)                            # full amount (Billink)
organization.mollie_capture(payment, amount: BigDecimal("50.00")) # partial, for methods that allow it
```

`mollie_capture` fetches the live payment from Mollie and raises
`MolliePay::PaymentNotAuthorized` unless its status is `authorized`. It returns
the SDK capture object (`Mollie::Payment::Capture`); its status is in
`capture.attributes["status"]` (`pending`, `succeeded`, `failed`). The payment
becomes `paid` through the next webhook, which fires `on_mollie_payment_paid`.
If a capture call times out, check `payment.mollie_record.amount_captured`
before retrying.

The capture deadline is in `payment.mollie_record.attributes["capture_before"]`
(the SDK exposes no accessor for it).

### Releasing

```ruby
organization.mollie_release_authorization(payment)
```

Same ownership and live-status checks as capture. Mollie processes the release
asynchronously and does not guarantee it succeeds. When nothing was captured,
the payment becomes `canceled` through the next webhook, which fires
`on_mollie_payment_canceled`. When a capture already succeeded (a partial
capture on methods that allow it; Billink is full-capture only), Mollie moves
the payment to `paid` instead and `on_mollie_payment_paid` fires. If Mollie does
not honor the release, the payment stays `authorized` and you can retry or
capture.

Refunds (`mollie_refund`) apply only after capture.

## Subscription plan swap (upgrade/downgrade)

Change a customer's subscription amount and/or interval without canceling:

```ruby
organization.mollie_swap_subscription(amount: BigDecimal("49.99"))                     # change amount only
organization.mollie_swap_subscription(interval: "1 year")                              # change interval only
organization.mollie_swap_subscription(amount: BigDecimal("49.99"), interval: "1 year") # change both
organization.mollie_swap_subscription(name: "addon", amount: BigDecimal("19.99"))      # named subscription
```

This uses the Mollie Update Subscription API (`PATCH`) to modify the existing
subscription in place. The change takes effect on the **next billing cycle** —
Mollie does not calculate proration.

- Returns the existing subscription unchanged if the values are already the same (no API call)
- Raises `SubscriptionNotFound` if no active or pending subscription exists for the name
- Fires `on_mollie_subscription_swapped(subscription, previous_amount:, previous_interval:)`

### Proration

Mollie does not handle proration. If you need to charge the upgrade difference
immediately, use the swap hook:

```ruby
def on_mollie_subscription_swapped(subscription, previous_amount:, previous_interval:)
  if subscription.amount > previous_amount
    difference = subscription.amount - previous_amount
    mollie_pay_once(
      amount: difference,
      description: "Plan upgrade proration",
      redirect_url: billing_url
    )
  end
end
```

## Syncing subscriptions

Mollie sends no webhook when it cancels, suspends, or completes a subscription
on its own. Schedule `MolliePay::SyncSubscriptionsJob` in your app's recurring
job runner (Solid Queue `config/recurring.yml`, cron, Sidekiq-Cron, GoodJob):

```ruby
# Scheduled sweep — enqueues one SyncSubscriptionJob per pending/active subscription
# on the sweep job's queue_name (default :default)
MolliePay::SyncSubscriptionsJob.perform_later

# Single subscription (also works for a suspended subscription on demand)
MolliePay::SyncSubscriptionJob.perform_later(subscription)

# Synchronous single-subscription sync (reloads and returns the subscription)
subscription.sync_with_mollie
```

Each sync fetches `GET /v2/customers/:customer_id/subscriptions/:id`, reconciles
all pages of that subscription's payments (`GET .../payments?limit=250`,
skipping unchanged local payments), and records the subscription status through
`Subscription.record_from_mollie` so `on_mollie_subscription_*` and payment
hooks fire. A `404 Not Found` on the subscription fetch itself marks the
subscription `canceled` locally and enqueues `on_mollie_subscription_canceled`
once via `NotifyBillableJob`.

## Errors

| Error | Raised when |
|---|---|
| `MolliePay::ConfigurationError` | `api_key` or `host` is missing at boot, `request_signing_key` is invalid, or no `redirect_url` is available |
| `MolliePay::InvalidAmount` | `MolliePay.mollie_amount` (including `payment_methods`, `mollie_subscribe`, `mollie_swap_subscription`, `mollie_capture`, `mollie_refund`, and payment/invoice line items) receives a non-finite amount, an amount above `MolliePay::MAX_AMOUNT`, or more than four decimal places. Note: `mollie_pay_once` and `mollie_pay_first` call `payment.validate!` before converting the top-level `amount`, so an invalid payment `amount` raises `ActiveRecord::RecordInvalid` instead |
| `MolliePay::MandateRequired` | `mollie_subscribe` is called without a valid mandate, or with a `mandate:` whose status is not `"valid"` |
| `MolliePay::MandatePending` | `RefreshPendingMandateJob` exhausts retries while a mandate is still `pending` at Mollie |
| `MolliePay::SubscriptionNotFound` | `mollie_cancel_subscription` or `mollie_swap_subscription` is called without an active or pending subscription |
| `MolliePay::PaymentNotCancelable` | `mollie_cancel_payment` is called on a payment Mollie says is not cancelable |
| `MolliePay::RefundNotCancelable` | `mollie_cancel_refund` is called on a refund whose live Mollie status is not `queued`, `pending`, or `canceled` (i.e. `processing`, `refunded`, or `failed`) |
| `MolliePay::PaymentNotAuthorized` | `mollie_capture` or `mollie_release_authorization` is called on a payment whose live Mollie status is not `authorized` |
| `MolliePay::InvalidSignature` | Next-gen webhook HMAC-SHA256 signature verification fails |
| `MolliePay::InvoiceNotUpdatable` | `mollie_mark_invoice_paid` is called on a sales invoice that is not `issued` |
| `MolliePay::StaleSyncError` | A concurrent writer updated a synced record mid-flight (retried automatically by sync jobs) |

All inherit from `MolliePay::Error < StandardError`.

## Configuration

| Option | Required | Default | Description |
|---|---|---|---|
| `api_key` | Yes | — | Your Mollie API key (`test_*` or `live_*`) |
| `host` | Yes | — | Your application's public URL (e.g. `https://yourapp.com`) |
| `default_redirect_path` | No | — | Path where Mollie sends customers back after payment (e.g. `/payments/:id`) |
| `currency` | No | `"EUR"` | ISO 4217 currency code for new payments/subscriptions |
| `webhook_signing_secret` | No | — | HMAC-SHA256 secret (string or array of strings for rotation) for `/webhook_events`. When unset, `/webhook_events` answers `404`; see [webhooks](webhooks.md) |
| `request_signing_key` | No | — | Ed25519 private key that signs every request to Mollie, as PEM or as its single line of base64. Required once a public key is registered on the API key; see [request signing](request-signing.md) |
