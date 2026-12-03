# AGENTS.md

Instructions for AI agents working in this codebase. Read fully before
making any changes.

---

## What this project is

`mollie_pay` is a mountable Rails engine that provides Mollie payment
integration for SaaS applications. It handles customers, mandates,
subscriptions, one-off payments, refunds and webhooks. It is headless —
no views, one webhook endpoint, pure business logic.

---

## Engine family charter

`mollie_pay` is a member of the engine family and follows the shared charter:
https://github.com/pbcbv/engine-family/blob/main/ENGINE-FAMILY.md (see also ADR 003).
Two conventions this repo adopts from it:

- **UUIDv7 string primary keys.** Every model has a `:string` PK assigned by the copied
  `MolliePay::HasUuid` concern (`SecureRandom.uuid_v7`, `before_create`), included via
  `MolliePay::ApplicationRecord`. Foreign-key and polymorphic `*_id` columns (including the
  host `owner`) are `:string`. Greenfield — no integer-PK backfill.
- **Headless with one exception.** The engine ships no controllers or views beyond the
  Mollie webhook controller and its jobs, which are the one allowed mountable exception to
  the headless rule.

---

## Non-negotiable rules

- **No service objects.** Behaviour belongs on the model that owns the data.
  If you are reaching for `app/services/`, stop and put the method on the
  model instead.
- **No RSpec, no FactoryBot, no Mocha.** Tests use Minitest and fixtures only.
  `bin/rails test` is the only test command.
- **No gems without justification.** Every dependency must earn its place.
  The only runtime dependencies are `rails` and `mollie-api-ruby`.
- **No custom action names.** Controllers use only standard REST actions:
  `index`, `show`, `new`, `create`, `edit`, `update`, `destroy`.
  If you need a new action, introduce a new resource instead.
- **No JavaScript, no asset pipeline, no views.** This engine is headless.
  Delete anything the generator adds in `app/assets`, `app/helpers` or
  `app/views`.
- **Money is a `decimal(15,4)` column and a `BigDecimal` in Ruby, never
  integer cents and never a Float.** This is the family rule (charter, ADR 006).
  Four decimals is what accounting software keeps. Fifteen significant digits
  because SQLite stores a decimal as a REAL and a double holds exactly fifteen.
  Amounts stop at `MolliePay::MAX_AMOUNT` (a hundred million), which leaves room
  for sums. Refuse a fifth decimal instead of letting the column round it.
  Convert to Mollie's wire format only at the API boundary, using
  `MolliePay.mollie_amount` and `mollie_value_to_decimal`. `mollie_amount` is the
  one place an amount is rounded (half up, to the currency's minor unit). Never
  `format("%.2f", amount)`, which goes through a Float. No registered money cast.

---

## Architecture

There is no `app/services/`. There are no presenters, decorators, form
objects or interactors.

---

## How the webhook flow works

```
POST /mollie_pay/webhooks
  → WebhooksController#create
  → validates mollie_id format: (tr|sub|re|stl)_[a-zA-Z0-9]{1,64}
  → ProcessWebhookJob.perform_later(mollie_id)
  → head :ok

ProcessWebhookJob#perform(mollie_id)
  → routes by ID prefix (tr_ → Payment, sub_ → Subscription, re_ → Refund)
  → fetches current state from Mollie API
  → upserts local record via Model.record_from_mollie
  → enqueues NotifyBillableJob for the on_mollie_* hook ONLY if status actually changed
  → on failure: ActiveJob retries with polynomial backoff (5 attempts)
  → discards Mollie::ResourceNotFoundError (404) and RecordNotFound — no retry
```

**No `WebhookEvent` model — by design.** There is no intermediate event table.
The controller validates and enqueues. The job does the work. Domain models own
their state. ActiveJob owns retries. This follows the 37signals principle: don't
create mutable infrastructure records when the real state already lives on domain
models (Payment, Subscription, Refund) and the retry/failure tracking already
lives in ActiveJob. Mollie sends only an `id` — we always fetch the full object
from the API. The API key is the verification — no signature needed.

**Do not re-introduce a webhook event model.** If you need an audit trail of
Mollie webhooks, check Mollie's dashboard. If you need to know why a payment is
in a certain state, check the domain model's status and transition timestamps.

**Idempotency and stale-response protection:** `Payment`, `Subscription`,
`Refund`, `SalesInvoice`, and `Mandate` include `MolliePay::Syncable` and define
transitive `ALLOWED_FROM` status transition tables. Existing-row updates run
through conditional SQL `UPDATE` statements (`update_all` with `COALESCE` for
write-once timestamps) after upfront `validate!`, so the database atomically
arbitrates both stale status rejection and which writer enqueues
`NotifyBillableJob` without holding a database lock across Mollie API calls. For
versioned models with cycles or mutable fields (`Payment`, `Subscription`,
`SalesInvoice`), `ProcessWebhookJob`, `ProcessWebhookEventJob`, and
`SyncSubscriptionJob` read `sync_version` before calling Mollie, pass
`expected_version:`, and retry uncached up to 3 total attempts on
`MolliePay::StaleSyncError` (with ActiveJob `retry_on MolliePay::StaleSyncError`
capped at 2 attempts). Already-converged snapshots and strictly stale statuses
short-circuit without re-fetching. Each hook runs in its own
`NotifyBillableJob`, enqueued after the database write, so hooks remain
at-least-once and must be idempotent.

**Scheduled subscription sync:** Mollie sends no webhook for subscription status
changes (`canceled`, `suspended`, `completed`). Hosts schedule
`SyncSubscriptionsJob` (`retry_on StandardError`, 5 attempts), which walks
`Subscription::ACTIVE_STATUSES` (`pending`, `active`) via `find_each` and
enqueues `SyncSubscriptionJob.set(queue: queue_name).perform_later(subscription)`.
`SyncSubscriptionJob` reloads the subscription uncached inside `with_stale_sync_retry`
and calls `Subscription#sync_with_mollie(expected_version:)`. `sync_with_mollie`
defaults to reading the live `sync_version` before the HTTP call, rescues
`Mollie::ResourceNotFoundError` strictly around `mollie_record` (marking
canceled via block-yielding `mark_canceled! { notify_billable(status: "canceled") }`),
guards mid-flight deletion across payment pages and re-fetches, reconciles
paginated `ms.payments(limit: 250)` before skipping converged subscriptions via
`Subscription.synced_with_mollie?` or calling `Subscription.record_from_mollie`
(skipping converged payments via `Payment.synced_with_mollie?` and recovering
single-payment `StaleSyncError` via uncached `Mollie::Payment.get`), and reloads
`self`. Chargeback reconciliation runs asynchronously via `SyncChargebacksJob`
enqueued from `Payment.record_from_mollie` whenever `amount_charged_back`
changes, so transient chargeback API errors retry independently.

**Concurrent INSERT race:** `MolliePay::ApplicationRecord.save_new_mollie_record`
scopes collision recovery strictly to the `new_record?` `INSERT` path, rescuing
both `ActiveRecord::RecordNotUnique` and sole-error `:mollie_id` `:taken`
`ActiveRecord::RecordInvalid`, then falling through once into the guarded
existing-row update path so a losing writer's newer status is preserved rather
than dropped. On `Subscription`, collisions on the partial unique index for a
different `mollie_id` still raise `ActiveRecord::RecordNotUnique`.
`Billable#create_mollie_payment` recovers the same way when a webhook inserts
the payment first, delegating to `Payment#attach_checkout_url!` to attach
`checkout_url` via `COALESCE` without regressing status. When `default_redirect_path`
embeds `:id`, `Payment.record_from_mollie` reuses that unused UUIDv7 via
`Configuration#payment_id_from_redirect_url` so checkout returns to the persisted
payment ID.

**Concurrent customer creation:** two `mollie_customer!` calls for one owner can
both find no customer and each create one at Mollie. The call whose insert loses
rescues `RecordInvalid`/`RecordNotUnique`, returns the saved customer, and
enqueues `DeleteMollieCustomerJob` with the id of the customer it created. The
job deletes that customer at Mollie, retries with polynomial backoff (5
attempts) and discards a Mollie 404. Its argument is the only record of that
id. Each call sends a random idempotency key: a key derived from the owner made
Mollie replay a deleted customer's id within the hour. No lock is held across
the Mollie call (see #137).

---

## Models

Each model has three things and nothing more:

1. **Constants** — single source of truth for valid status strings
2. **Scopes** — answer the business questions that need SQL
3. **`mollie_record`** — lazy fetch from Mollie API for display data

Timestamps for state transitions (`paid_at`, `canceled_at`, etc.) are set
once when the transition is first observed, never overwritten.

### `record_from_mollie` pattern

Synced models include `MolliePay::Syncable`, define `ALLOWED_FROM`, and accept
an optional `expected_version: UNTRACKED` on versioned models (`Payment`,
`Subscription`, `SalesInvoice`):

```ruby
def self.record_from_mollie(mollie_object, expected_version: UNTRACKED)
  customer = Customer.includes(:owner).find_by!(...)
  record = find_or_initialize_by(mollie_id: mollie_object.id)
  record, outcome = sync_from_mollie(
    record,
    target_status:          mollie_object.status,
    attributes:             ...,
    coalesce_attributes:    ...,
    association_attributes: { customer: customer },
    expected_version:       expected_version
  )
  # Notify on :inserted / :transitioned using mollie_object.status (the won target_status)
end
```

The database decides both whether a status transition is allowed and which
concurrent writer won the hook (`rows == 1`), and hooks are selected from the
won `target_status` rather than the post-reload `record.status` so a concurrent
second transition before `reload` cannot dispatch the wrong hook. Direct
`Billable` status/field writers (`mollie_cancel_payment`,
`mollie_cancel_subscription`, `mollie_swap_subscription`,
`mollie_mark_invoice_paid`, `mollie_revoke_mandate`, `create_mollie_payment`)
route through matching conditional model methods (`mark_canceled!`,
`record_swap!`, `mark_paid!`, `mark_invalid!`, `attach_checkout_url!`) that all
return `self` (yielding `self` when a gated hook should fire) so racing webhooks
see bumped `sync_version` values and terminal states. The `includes(:owner)`
avoids N+1 queries when calling hooks.

`mollie_value_to_decimal` is defined on `ApplicationRecord` and shared by all
models that convert Mollie amounts (parses Mollie's `value` string to BigDecimal).

---

## Billable concern

The public API for host app developers. Include it in one model:

```ruby
class Organization < ApplicationRecord
  include MolliePay::Billable
end
```

The `included` block sets up these associations automatically:

```ruby
included do
  has_one  :mollie_customer,      class_name: "MolliePay::Customer", as: :owner, dependent: :destroy
  has_many :mollie_subscriptions, through: :mollie_customer, source: :subscriptions, class_name: "MolliePay::Subscription"
  has_many :mollie_payments,      through: :mollie_customer, source: :payments,      class_name: "MolliePay::Payment"
  has_many :mollie_mandates,      through: :mollie_customer, source: :mandates,      class_name: "MolliePay::Mandate"
end
```

**Note:** `class_name` is required on cross-namespace `has_many :through`
associations. Rails cannot resolve engine-namespaced models when the including
model is in the host app namespace.

`mollie_create_mandate` creates a SEPA DD mandate directly and **requires prior
customer consent** — see [docs/mandates.md](docs/mandates.md).

**Named subscriptions:** All subscription methods accept `name:` with a default
of `"default"`. This allows multiple concurrent subscriptions per customer
(e.g., `"default"` + `"analytics_addon"`). A partial unique index prevents
duplicate active/pending subscriptions per name per customer.

Event hooks (`on_mollie_*`) are overridden in the host model and are all no-ops
by default.

---

## Configuration

```ruby
MolliePay.configure do |config|
  config.api_key               = ENV["MOLLIE_API_KEY"]
  config.host                  = ENV["MOLLIE_HOST"]
  config.default_redirect_path = "/payments/:id"
  config.currency              = "EUR"
  config.webhook_signing_secret = ENV["MOLLIE_WEBHOOK_SIGNING_SECRET"]
  config.request_signing_key    = ENV["MOLLIE_REQUEST_SIGNING_KEY"]
end
```

The engine initializer wires `api_key` to `Mollie::Client.configure`
automatically. No separate Mollie SDK setup is needed.

**Next-Gen Webhooks:** Set `webhook_signing_secret` to enable HMAC-SHA256
verification for the `/webhook_events` endpoint. Accepts a string or an
array of strings (for secret rotation). If not set, the endpoint answers
`404` and accepts no events.

**Request signing:** Set `request_signing_key` (an Ed25519 private key as
PEM) to sign every request to Mollie with `X-Client-Signature` and
`X-Client-Signed-At`. `MolliePay::RequestSignature` does this. The SDK has no
hook for it, so the engine prepends into `Mollie::Client#perform_http_call` and
signs in `Net::HTTP#request`, only for requests sent from inside that call.
The key is read as PEM, as PEM with `\n` written out, or as the single line of
base64 between the PEM's first and last line (`RequestSignature.read_key`).
Three rake tasks help a host with it (`lib/tasks/mollie_pay_tasks.rake`):
`mollie_pay:request_signing:generate`, `public_key` and `verify`, the last
through `RequestSignature.status`. `docs/request-signing.md` is the host's
guide. `bin/e2e-request-signing` checks signing against Mollie's real API and
is never part of `bin/rails test`.

**Next-gen events:** `ProcessWebhookEventJob` syncs only `sales-invoice.*`
events: it finds the local `SalesInvoice` by `entityId`, fetches the invoice
from Mollie and calls `SalesInvoice.record_from_mollie` with that invoice's
customer (the event carries none). An invoice with no local record is logged
and discarded. Every other type, `payment.*` and `refund.*` included, is logged
and ignored, because classic webhooks already sync those.

**Note:** `ProcessWebhookEventJob` receives event data with **camelCase**
string keys (e.g., `event["entityId"]`, not `event["entity_id"]`), unlike
classic webhooks where the Mollie SDK converts to snake_case.

---

## Mollie API reference

The official Mollie API Reference at https://docs.mollie.com/reference/overview
is the **source of truth** for all API integration work. Always verify response
structures, field names, and endpoint behaviour against these docs.

**Do not rely solely on `mollie-api-ruby` class definitions.** The gem may not
expose all API fields via `attr_accessor` (e.g., `reason` on chargebacks). The
full response data is always available via `mollie_object.attributes` — a hash
stored by `Mollie::Base` containing every field the API returned.

**Key SDK behaviour:** `Mollie::Util.nested_underscore_keys` converts all API
response keys from camelCase to snake_case. This means:
- The API returns `createdAt`, `paymentId`, `settlementAmount`
- After SDK parsing, these become `created_at`, `payment_id`, `settlement_amount`
- JSON test fixtures must use camelCase (matching the real API)

---

## Testing

- Framework: **Minitest** (Rails default)
- Fixtures only — no factories
- WebMock is loaded for all tests — no real HTTP ever leaves the test suite
- Mollie API objects are stubbed with plain `OpenStruct` or `Object.new` with
  `define_singleton_method`
- Use `Model.stub(:method, value)` blocks for isolation — never Mocha
- JSON test fixtures in `lib/mollie_pay/test_fixtures/` must match real Mollie
  API responses exactly — use **camelCase** keys, include all fields the API
  returns. Never copy fixtures from the `mollie-api-ruby` gem without verifying
  against the live API first.

### Running tests

```sh
bin/rails test              # full suite
bin/rails test test/models  # models only
bin/rails test test/controllers
bin/rails test test/jobs
```

---

## Conventions

- Prefer `find_or_initialize_by` + `update!` over separate `create` and `update` paths
- Prefer `exists?` over `present?` for AR queries
- Use `Time.current` not `Time.now`
- Use `Date.today` not `Date.new`
- Raise named errors from `MolliePay::Error` subclasses, never raw `RuntimeError`
- All money amounts: **`BigDecimal`** in a `decimal(15,4)` column,
  converted to Mollie's wire format only at the API call boundary
- Use `params.expect` not `params.require.permit` (Rails 8+)
- Expanded conditionals over guard clauses — guard clauses only for early
  returns at the top of a method, never mid-method
- Method ordering: constants → associations → validations → scopes →
  class methods → public instance methods → `private` → private methods
  ordered by invocation order (callers before callees)
- Concerns named as capabilities: adjective-style (`Billable`), not
  noun-style

---

## Git workflow

- **Squash merge only.** All PRs are merged with `--squash`. Never use regular
  merge commits. The git history must be linear and clean.
- **CI must pass before merging.** Always verify that tests and rubocop pass in
  CI before merging any PR. Use `gh pr checks` to confirm.
- **Force push with lease.** When force-pushing is necessary, always use
  `--force-with-lease`, never `--force`.

---

## What not to add

- Views of any kind
- JavaScript
- CSS
- Custom non-REST controller actions
- Service objects
- Presenters or decorators
- Form objects
- Additional gems unless absolutely unavoidable
