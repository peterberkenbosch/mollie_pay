# MolliePay

[![Gem Version](https://img.shields.io/gem/v/mollie_pay)](https://rubygems.org/gems/mollie_pay)
[![CI](https://github.com/peterberkenbosch/mollie_pay/actions/workflows/ci.yml/badge.svg)](https://github.com/peterberkenbosch/mollie_pay/actions/workflows/ci.yml)

A mountable Rails engine for Mollie payments in SaaS applications. Handles
customers, mandates, subscriptions, one-off payments, refunds, chargebacks
and webhooks. You write the business logic; MolliePay handles the Mollie
plumbing.

Rails 8.1+, Mollie-native.

## Philosophy

- **Headless.** No views, no UI opinions. One mounted webhook endpoint, nothing else.
- **Lean data model.** Only business-critical fields are stored locally. Everything else is fetched from Mollie on demand via `record.mollie_record`.
- **Hooks, not events.** Override plain Ruby methods in your model. No event bus, no pub/sub, no callbacks to register.
- **Boring Rails.** Models do the work. No service objects, no form objects, no interactors.
- **Idempotent.** Hooks fire only on actual state transitions. Duplicate webhooks are handled safely.
- **BigDecimal, never cents.** All amounts are `BigDecimal`, stored in `decimal(15,4)` columns. Conversion to Mollie's wire format happens only at the API boundary.

## Installation

```sh
bundle add mollie_pay
bin/rails generate mollie_pay:install
```

Or add it to your `Gemfile`:

```ruby
gem "mollie_pay"
```

```sh
bundle install
bin/rails generate mollie_pay:install
```

### Upgrading

```sh
bundle update mollie_pay
bin/rails mollie_pay:install:migrations db:migrate
```

Check the [Changelog](https://github.com/peterberkenbosch/mollie_pay/blob/master/CHANGELOG.md) for migration notes and breaking changes before deploying.

Mount the engine in `config/routes.rb`:

```ruby
mount MolliePay::Engine => "/mollie_pay"
```

Configure in `config/initializers/mollie_pay.rb`:

```ruby
MolliePay.configure do |config|
  config.api_key               = ENV["MOLLIE_API_KEY"]
  config.host                  = ENV["MOLLIE_HOST"]
  config.default_redirect_path = "/payments/:id"
  config.currency              = "EUR"
end
```

### Request signing

Mollie can require every API request to be signed with an Ed25519 key
([request signing](https://docs.mollie.com/reference/request-signing)). Once a
public key is registered on an API key, Mollie rejects unsigned requests made
with it with `401`.

```sh
bin/rails mollie_pay:request_signing:generate   # prints the public key and the private key, once
```

```ruby
config.request_signing_key = ENV["MOLLIE_REQUEST_SIGNING_KEY"]
```

Paste the public key into the API key in the Mollie dashboard, store the
private key as a secret, and check the result from the deployed app:

```sh
bin/rails mollie_pay:request_signing:verify
```

[docs/request-signing.md](docs/request-signing.md) says where to keep the
private key, what to do when it leaks or is lost, and how to rotate it.

## Setup

Include `MolliePay::Billable` in your paying model:

```ruby
class Organization < ApplicationRecord
  include MolliePay::Billable
end
```

## Usage

### First payment (establishes mandate)

```ruby
payment = current_organization.mollie_pay_first(
  amount: BigDecimal("10.00"), description: "Activation fee"
)
redirect_to payment.checkout_url
```

### Subscribe (requires mandate)

```ruby
current_organization.mollie_subscribe(
  amount: BigDecimal("25.00"), interval: "1 month", description: "Monthly plan"
)
```

Named subscriptions for multiple concurrent plans:

```ruby
current_organization.mollie_subscribe(
  amount: BigDecimal("10.00"), interval: "1 month", description: "Analytics",
  name: "analytics_addon"
)
```

Pin a subscription to a specific valid mandate (for example, inside
`on_mollie_mandate_created(mandate)` when a customer has more than one valid
mandate):

```ruby
current_organization.mollie_subscribe(
  amount: BigDecimal("25.00"), interval: "1 month", description: "Monthly plan",
  mandate: mandate
)
```

### One-off payment

```ruby
payment = current_organization.mollie_pay_once(
  amount: BigDecimal("75.00"), description: "Extra service"
)
redirect_to payment.checkout_url
```

### Pay later with Billink (beta)

Billink is a buy-now-pay-later method for consumers in the Netherlands,
Belgium and Germany. It needs order lines, a billing address and manual
capture; the customer pays Billink within 14 days of capture.

```ruby
payment = current_organization.mollie_pay_once(
  amount: BigDecimal("121.00"), description: "Order 1001",
  method: "billink", capture_mode: "manual", locale: "nl_NL",
  billing_address: {
    given_name: "Jan", family_name: "Jansen", street_and_number: "Keizersgracht 126",
    postal_code: "1015 CW", city: "Amsterdam", country: "NL", email: "jan@example.com"
  },
  lines: [ {
    description: "Widget", quantity: 1, unit_price: BigDecimal("121.00"),
    total_amount: BigDecimal("121.00"), vat_rate: "21.00", vat_amount: BigDecimal("21.00")
  } ]
)
redirect_to payment.checkout_url

# Later, once the payment is authorized and the order has shipped:
current_organization.mollie_capture(payment)

# Or, to cancel the order before shipping:
current_organization.mollie_release_authorization(payment)
```

See [docs/api.md](docs/api.md#pay-later-with-billink) for the full lifecycle.

### Upgrade or downgrade

```ruby
current_organization.mollie_swap_subscription(amount: BigDecimal("49.99"))
current_organization.mollie_swap_subscription(amount: BigDecimal("49.99"), interval: "1 year")
current_organization.mollie_swap_subscription(name: "analytics_addon", amount: BigDecimal("19.99"))
```

Changes take effect on the next billing cycle. See [docs/api.md](docs/api.md)
for proration guidance.

### Mandates

Create SEPA Direct Debit mandates directly (for mandate migrations or
pre-existing bank relationships):

```ruby
mandate = current_organization.mollie_create_mandate(
  method: "directdebit",
  consumer_name: "Jane Doe",
  consumer_account: "NL55INGB0000000000",
  signature_date: Date.today
)
```

> **Important:** Direct mandate creation requires prior customer authorization.
> See [docs/mandates.md](docs/mandates.md) for SEPA compliance requirements.
> For most applications, use `mollie_pay_first` instead — Mollie's checkout
> handles consent and bank authentication automatically.

Revoke a mandate:

```ruby
current_organization.mollie_revoke_mandate(mandate)
```

### Customer management

```ruby
current_organization.mollie_update_customer(name: "New Name", email: "new@example.com")
current_organization.mollie_delete_customer  # cascades to all local records
```

### Cancel, update, and refund

```ruby
current_organization.mollie_cancel_subscription
current_organization.mollie_cancel_payment(payment)
current_organization.mollie_update_payment(payment, description: "Updated")
current_organization.mollie_refund(payment)              # full
current_organization.mollie_refund(payment, amount: BigDecimal("5.00")) # partial
current_organization.mollie_cancel_refund(refund)        # queued or pending refunds only
```

### Payment methods

```ruby
MolliePay.payment_methods                        # all enabled methods
MolliePay.payment_methods(amount: BigDecimal("10.00")) # filtered by amount
MolliePay.payment_method("ideal")                # single method details
```

### Listing resources

Read-only account-wide live queries for admin and reconciliation use (for
tenant-facing views, use `Billable` associations instead). See
[docs/api.md](docs/api.md#listing-resources) for per-endpoint options and
cursor pagination.

```ruby
MolliePay.payments(limit: 25, sort: "desc")
MolliePay.refunds(limit: 25)
MolliePay.chargebacks(limit: 25)
MolliePay.subscriptions(limit: 25)
```

### Sales Invoices (beta)

Create, retrieve, and manage sales invoices through Mollie's Sales Invoices API.
`mollie_create_sales_invoice` creates the invoice at Mollie and stores a local
`MolliePay::SalesInvoice` with its status, amount, currency, invoice number,
recipient identifier, memo, and issued, paid and due dates.
`mollie_mark_invoice_paid` marks an issued invoice paid at Mollie and on the
local record. To have the local record follow a status change made at Mollie,
such as the customer paying the invoice, subscribe a next-gen webhook to the
`sales-invoice.*` events (see [docs/webhooks.md](docs/webhooks.md)).
`invoice.mollie_record` fetches the full, current invoice from Mollie.

```ruby
# Create a draft invoice (returns a MolliePay::SalesInvoice)
invoice = current_organization.mollie_create_sales_invoice(
  lines: [{ description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") }]
)

# Create and send immediately
invoice = current_organization.mollie_create_sales_invoice(
  status: "issued",
  lines: [{ description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") }],
  email_details: { subject: "Your invoice", body: "Please pay within 30 days" }
)

# With explicit recipient (overrides auto-populated fields)
invoice = current_organization.mollie_create_sales_invoice(
  recipient: { type: "business", organization_name: "Acme B.V.", email: "billing@acme.nl" },
  lines: [{ description: "Consulting", quantity: 10, vat_rate: "21.00", unit_price: BigDecimal("150.00") }],
  payment_term: "30 days",
  memo: "Thank you for your business!"
)

# With a deterministic idempotency key for safe retries (for example inside a hook)
invoice = current_organization.mollie_create_sales_invoice(
  status: "paid",
  recipient: snapshot_recipient,
  lines: [ { description: "Pro plan", quantity: 1, vat_rate: "21.00", unit_price: BigDecimal("89.00") } ],
  idempotency_key: "sales-invoice-#{current_organization.id}-#{payment.id}"
)

# Local records
current_organization.mollie_sales_invoices          # ActiveRecord relation
current_organization.mollie_sales_invoices.issued   # also .draft, .paid, .overdue
issued = current_organization.mollie_sales_invoices.issued.first
current_organization.mollie_mark_invoice_paid(issued) # issued invoices only
issued.mollie_record                                # => Mollie::SalesInvoice

# Straight to Mollie: these return Mollie::SalesInvoice objects and do not
# create or change a local record
mollie_si = MolliePay.sales_invoice("invoice_abc123")
mollie_sis = MolliePay.sales_invoices
MolliePay.update_sales_invoice("invoice_abc123", memo: "Updated memo")
MolliePay.delete_sales_invoice("invoice_abc123")  # draft only
```

Line item `unit_price` accepts a `BigDecimal` and is converted automatically.
The Billable convenience method auto-populates the recipient from your model's
`name` and `email` attributes.

Both `mollie_create_sales_invoice` and `MolliePay.create_sales_invoice` accept
an optional `idempotency_key:` keyword argument (defaulting to a generated
`SecureRandom.uuid` when omitted or `nil`). The key is sent in the
`Idempotency-Key` HTTP header and never in the JSON body; blank values,
non-String values, and string-keyed `"idempotency_key"` options raise
`ArgumentError` before any HTTP request is made. On retry,
`mollie_create_sales_invoice` returns an already-persisted local invoice for
the same customer unchanged (without regressing status or re-enqueuing hooks)
and raises `MolliePay::Error` if the replayed invoice belongs to another
customer.

When supplying `idempotency_key:`, derive it from an immutable, tenant-scoped
operation identifier (such as the billable or customer ID plus the payment or
order ID) rather than hashing mutable fields or forwarding raw end-user
headers, and pass stable snapshotted parameters on retry (including an explicit
`recipient:` if billable attributes can change). Mollie caches idempotency keys
across the API key for 1 hour (`POST /v2/sales-invoices` sends no `customerId`,
and the local customer check only runs after the original row commits). Mollie
errors propagate as `Mollie::RequestError`: `400 Bad Request` when reusing a
key with different parameters or endpoint, and `409 Conflict` for concurrent
in-flight duplicates (retryable with backoff, and also returned on
`/v2/sales-invoices` parameter mismatches after `422`).

### Query state

```ruby
org.mollie_subscribed?      # => true/false
org.mollie_mandated?        # => true/false
org.mollie_subscription     # => MolliePay::Subscription or nil
org.mollie_mandate          # => MolliePay::Mandate or nil
org.mollie_payments.paid    # ActiveRecord relation
```

## Webhooks

Point Mollie to `POST https://yourapp.com/mollie_pay/webhooks`. MolliePay
validates the ID, enqueues a background job, and responds `200 OK` immediately.
The job fetches the current state from Mollie and upserts the local record.
Chargebacks are detected automatically via payment amount comparison.

See [docs/webhooks.md](docs/webhooks.md) for details on verification,
idempotency, chargeback detection, Active Job configuration, and rate limiting.

### Keeping subscriptions in sync

Mollie does not send webhooks when a subscription's own status changes — for
example, when Mollie cancels a subscription after exhausted payment retries or
a bank rejection, suspends it because a mandate became invalid, or completes it
after `times` payments. Schedule `MolliePay::SyncSubscriptionsJob` to keep local
subscriptions and missed recurring payments in sync:

```yaml
# config/recurring.yml (Solid Queue)
production:
  mollie_pay_sync_subscriptions:
    class: MolliePay::SyncSubscriptionsJob
    schedule: every day at 3am
```

If you use another scheduler (cron, Sidekiq-Cron, GoodJob), enqueue
`MolliePay::SyncSubscriptionsJob.perform_later` on a schedule.

The sweep selects local subscriptions in `MolliePay::Subscription::ACTIVE_STATUSES`
(`pending` and `active`) and enqueues one `MolliePay::SyncSubscriptionJob` per
subscription on the same queue (so scheduling the sweep on a dedicated queue
isolates sync traffic from `:default` webhooks). Each job reconciles missed or
updated subscription payments before recording the subscription's status so hooks
fire, and marks a subscription `canceled` locally (firing
`on_mollie_subscription_canceled`) if Mollie answers `404 Not Found` for the
subscription.

- **Do not run with a mismatched API key:** Mollie isolates `test_` and `live_`
  resources and answers `404` across modes. Running the sync with a `test_` key
  against a database of `live_` subscriptions (for example, a staging copy of
  production) will cancel those subscriptions locally.
- **Suspended subscriptions:** The sweep only walks `pending` and `active`
  subscriptions. To re-check a `suspended` subscription on demand, enqueue
  `MolliePay::SyncSubscriptionJob.perform_later(subscription)` or call
  `subscription.sync_with_mollie`.
- **Unbackfilled subscriptions:** If you imported existing Mollie subscriptions
  without their historical `MolliePay::Payment` rows, the first sync inserts
  those payments and enqueues their payment hooks — keep hooks idempotent.

## Reacting to events

Override hooks in your billable model. Each hook runs in a background job after
the change is saved, and that job retries a hook that raises, so a hook can run
more than once. Make hooks idempotent.

```ruby
class Organization < ApplicationRecord
  include MolliePay::Billable

  def on_mollie_mandate_created(mandate)
    # Mandate is valid and linked via mandate.payments — safe to subscribe with mandate: mandate
  end

  def on_mollie_payment_paid(payment)
    # One-off payment confirmed
  end

  def on_mollie_payment_authorized(payment)
    # Pay-later payment authorized — ship, then mollie_capture(payment)
  end

  def on_mollie_subscription_charged(payment)
    # Recurring payment succeeded
  end

  def on_mollie_subscription_canceled(subscription)
    # Subscription ended (fires via scheduled MolliePay::SyncSubscriptionsJob)
  end

  def on_mollie_refund_processed(refund)
    # Refund completed
  end

  def on_mollie_chargeback_received(chargeback)
    # Chargeback filed — take action
  end

  def on_mollie_subscription_swapped(subscription, previous_amount:, previous_interval:)
    # Plan changed — calculate proration if needed
  end
end
```

All hooks: `on_mollie_payment_paid`, `on_mollie_payment_authorized`,
`on_mollie_payment_failed`, `on_mollie_payment_canceled`,
`on_mollie_payment_expired`, `on_mollie_first_payment_paid`,
`on_mollie_subscription_charged`, `on_mollie_subscription_canceled`,
`on_mollie_subscription_suspended`, `on_mollie_subscription_completed`,
`on_mollie_mandate_created`, `on_mollie_refund_processed`,
`on_mollie_chargeback_received`, `on_mollie_chargeback_reversed`,
`on_mollie_subscription_swapped`, `on_mollie_sales_invoice_issued`,
`on_mollie_sales_invoice_paid`.

## Testing

```ruby
# test/test_helper.rb
require "mollie_pay/test_helper"

class ActiveSupport::TestCase
  include MolliePay::TestHelper
end
```

```ruby
stub_mollie_payment_create do
  payment = @org.mollie_pay_once(amount: BigDecimal("50.00"), description: "Test")
  assert_equal "open", payment.status
end
```

See [docs/testing.md](docs/testing.md) for the full helper reference.

## Documentation

- [Tutorial](docs/tutorial.md) — step-by-step guide
- [API Reference](docs/api.md) — data model, statuses, scopes, errors, configuration
- [Webhooks](docs/webhooks.md) — webhook flow, chargeback detection, idempotency, Active Job
- [Request signing](docs/request-signing.md) — generating the key pair, storing the private key, verifying, rotating
- [Mandates](docs/mandates.md) — SEPA DD mandate consent, compliance, web signature collection
- [Testing](docs/testing.md) — stub helpers and WebMock helpers
- [Changelog](https://github.com/peterberkenbosch/mollie_pay/blob/master/CHANGELOG.md) — release notes and migration guides
- [Releasing](https://github.com/peterberkenbosch/mollie_pay/blob/master/docs/RELEASING.md) — release process
- [RubyGems](https://rubygems.org/gems/mollie_pay) — published gem package

## Requirements

- Ruby 3.3+
- Rails 8.1+
- Active Job (any queue adapter)
- A [Mollie](https://my.mollie.com/dashboard/signup/7878281?lang=nl) account and API key

## License

MIT
