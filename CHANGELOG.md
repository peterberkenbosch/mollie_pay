# Changelog

All notable changes to this project will be documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

## [0.11.0] - 2026-12-08

### Added
- `Billable#mollie_cancel_refund(refund)` cancels a `queued` or `pending` refund
  via `DELETE /v2/payments/:payment_id/refunds/:refund_id` after verifying
  database ownership and live Mollie status, converges idempotently when live
  status is already `canceled` (or when Mollie returns `404` for a canceled
  refund whose parent payment still exists), raises
  `MolliePay::RefundNotCancelable` for `processing`/`refunded`/`failed` refunds,
  and updates the local record via SQL-guarded
  `MolliePay::Refund#mark_canceled!`.
- `MolliePay::Refund::CANCELABLE_STATUSES`, `MolliePay::Refund.canceled`,
  `MolliePay::Refund#canceled?`, `MolliePay::RefundNotCancelable`, and the
  `stub_mollie_refund_cancel` test helper.
- Read-only global list operations on `MolliePay`: `MolliePay.payments`,
  `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions`,
  forwarding keyword query options (compacting `nil` values and rejecting SDK
  `api_endpoint:`/`api_key:` overrides) and returning `Mollie::List` objects.
- Optional `idempotency_key:` keyword argument on
  `MolliePay.create_sales_invoice` and
  `MolliePay::Billable#mollie_create_sales_invoice` (defaulting to
  `SecureRandom.uuid` when omitted or `nil`, sent in the `Idempotency-Key`
  header and never in the JSON body, and rejecting blank, control-character,
  non-String, or string-keyed `"idempotency_key"` inputs with `ArgumentError`
  before any HTTP call), along with insert-only
  `MolliePay::SalesInvoice.record_created_from_mollie` replay protection that
  returns existing same-customer invoices unchanged and raises `MolliePay::Error`
  on cross-customer collisions.

### Fixed
- `MolliePay.sales_invoices` (`Mollie::SalesInvoice.all`) now returns sales
  invoices instead of an empty `Mollie::List`. `Mollie::SalesInvoice` overrides
  `embedded_resource_name` to return `"invoices"`, matching Mollie's
  `_embedded.invoices` HAL response key instead of falling back to
  `Mollie::Base`'s aliased `"salesinvoices"`.

## [0.10.0] - 2026-12-04

### Added
- Scheduled subscription syncing for status changes Mollie stops sending
  webhooks for (`canceled`, `suspended`, `completed`). Schedule
  `MolliePay::SyncSubscriptionsJob` (for example nightly in Solid Queue's
  `config/recurring.yml`) to fan out one `MolliePay::SyncSubscriptionJob` per
  `pending` or `active` subscription on the sweep job's queue. Each sync calls
  `MolliePay::Subscription#sync_with_mollie` to reconcile missed recurring
  payments (skipping already-converged local payments) and record subscription
  status through `Subscription.record_from_mollie` so hooks fire; a `404 Not
  Found` on the subscription fetch marks the subscription `canceled` locally and
  enqueues `on_mollie_subscription_canceled`.
- `MolliePay::Payment#mandate` (`belongs_to :mandate, optional: true`) and
  `MolliePay::Mandate#payments` (`has_many :payments, dependent: :nullify`)
  record the local mandate linked to each synced payment (both newly fetched
  first-payment mandates and already-stored mandates on recurring payments),
  persisted before `on_mollie_mandate_created` and `on_mollie_first_payment_paid`
  hooks are enqueued.
- `Billable#mollie_subscribe` now accepts an optional `mandate:` keyword
  (`MolliePay::Mandate`), verified against customer ownership and database
  `"valid"` status and sent to Mollie as `mandateId`, so re-authorizing
  customers with multiple valid mandates can target the new mandate without
  revoking older mandates first.
- `MolliePay::Payment#created_at_mollie` stores Mollie's `createdAt` timestamp
  (populated once from `mp.created_at` in `Payment.record_from_mollie` and
  when creating checkout payments), so hosts can read when Mollie created a
  recurring payment even when its webhook arrives late.
- Next-gen `sales-invoice.*` webhook events update the local
  `MolliePay::SalesInvoice`: `ProcessWebhookEventJob` fetches the invoice from
  Mollie and records it, so `on_mollie_sales_invoice_issued` and
  `on_mollie_sales_invoice_paid` fire when the status changes at Mollie. An
  event for an invoice with no local record is logged and discarded. Other
  event types are still logged and ignored.
- Request signing. Set `request_signing_key` to an Ed25519 private key (PEM)
  and every request the engine sends to Mollie carries `X-Client-Signature`
  and `X-Client-Signed-At`, as Mollie requires once a public key is registered
  on the API key. A key that is not Ed25519 raises
  `MolliePay::ConfigurationError` at boot. The key is read as PEM or as its
  single line of base64, which fits an environment variable.
- Rake tasks for the signing key: `mollie_pay:request_signing:generate` makes a
  key pair, `public_key` prints the public half of the configured key, and
  `verify` asks Mollie whether it enforces signing for the API key and accepts
  the app's signature. `docs/request-signing.md` says where to keep the private
  key and how to rotate it.
- The gem package now ships the six user guides linked from the README
  (`docs/api.md`, `docs/mandates.md`, `docs/request-signing.md`,
  `docs/testing.md`, `docs/tutorial.md`, and `docs/webhooks.md`).

### Changed
- **Breaking:** without `webhook_signing_secret`, `POST /webhook_events` answers
  `404` and queues nothing. Before, it accepted unsigned events from anyone and
  stored them in the job queue. Hosts that receive next-gen webhook events need
  to set the secret; hosts that use only classic webhooks need do nothing.
- **Breaking:** hooks run asynchronously and at least once, in their own job,
  instead of inside the call that saved the change. That covers every
  webhook-triggered hook, and also `on_mollie_mandate_created` from
  `mollie_create_mandate` and `on_mollie_sales_invoice_issued` from
  `mollie_create_sales_invoice`. Only `mollie_swap_subscription` and
  `mollie_mark_invoice_paid` still call their hook inline. Hooks are no longer
  guaranteed to run in a fixed order, for example `on_mollie_mandate_created`
  before `on_mollie_first_payment_paid`. Tests that assert a hook was called
  need to perform enqueued jobs or assert that `MolliePay::NotifyBillableJob`
  was enqueued.
- Chargeback reconciliation triggered by `Payment.record_from_mollie` now runs
  asynchronously in `MolliePay::SyncChargebacksJob` (polynomial backoff, 5
  attempts) so transient Mollie API errors on the chargebacks endpoint retry
  independently instead of being skipped when payment state has already
  converged.
- `MolliePay::Payment` and `mollie_pay_first` now accept a zero amount
  (`BigDecimal("0")`) for `"first"` payments so hosts can establish credit card
  and PayPal mandates without charging a fee. One-off and recurring payments
  still require an amount greater than zero.
- `mollie_cancel_subscription` returns the canceled subscription instead of
  `true`, like `mollie_subscribe` and `mollie_swap_subscription` return theirs.
- The README, tutorial and `docs/mandates.md` subscribe from
  `on_mollie_mandate_created` instead of `on_mollie_first_payment_paid`, which
  can run while the mandate is still pending.

### Fixed
- `MolliePay.mollie_amount` normalizes negative zero (e.g. `BigDecimal("-0.0")`
  or small negative amounts that round half-up to zero) to `"0.00"` (or `"0"`
  for zero-decimal currencies) instead of emitting `"-0.00"` or `"-0"` to
  Mollie's API.
- Out-of-order Mollie responses no longer move synced statuses backwards or fire
  duplicate transition hooks for payments, subscriptions, refunds, sales
  invoices, mandates, and chargebacks. `MolliePay::Syncable` enforces allowed
  status transitions and write-once timestamps in a single conditional SQL
  `UPDATE` with no database lock held across Mollie API calls, while
  `ProcessWebhookJob` and `ProcessWebhookEventJob` check an explicit
  `sync_version` counter on payments, subscriptions, and sales invoices and
  re-fetch when another writer updates the row mid-flight.
- `SalesInvoice.record_from_mollie` keeps `issued_at` and `paid_at` once set,
  as `Payment` does. A response fetched before the invoice was paid but saved
  after it no longer clears `paid_at`.
- The next-gen webhook endpoint answers `422` to an event without `resource`
  `"event"` or without a string `entityId`, as well as without `id` or `type`,
  and enqueues nothing. A signed JSON body that is not an object also gets
  `422` instead of raising.
- `SalesInvoice#mollie_amount` returns `nil` for an invoice without an amount
  or currency, such as a draft. It raised `ArgumentError` for a missing amount
  and returned a hash with a `nil` currency for a missing currency.
- `mollie_customer!` creates a new Mollie customer after `mollie_delete_customer`
  on the same owner object. Before, it returned the customer just deleted.
- Two calls that create an owner's Mollie customer at the same time no longer
  leave two customers at Mollie or raise. The call that saves second returns
  the customer the first one saved, and `MolliePay::DeleteMollieCustomerJob`
  deletes the one it created at Mollie, retrying when Mollie fails.
- `mollie_revoke_mandate` raises `MolliePay::Error` when the mandate belongs to
  another customer, before calling Mollie, as the payment methods already do.
- `mollie_mark_invoice_paid` raises `MolliePay::Error` when the invoice belongs
  to another customer, before calling Mollie. Before, it marked that invoice
  paid at Mollie and locally.
- `mollie_pay_once` and `mollie_pay_first` call Mollie before writing the
  payment, instead of inside a database transaction. On SQLite that
  transaction held the only write lock, so every other write in the app waited
  for Mollie's answer, up to the SDK's 60-second timeouts.
- `mollie_cancel_subscription` cancels a `pending` subscription. It looked only
  at `active` ones, while `mollie_subscribe` returns an existing `pending`
  subscription instead of creating another, so a pending subscription could be
  neither cancelled nor replaced.
- `mollie_cancel_subscription` marks the local subscription `canceled` when
  Mollie no longer knows it (404) or answers that it has already been cancelled
  (422). Mollie stops a subscription itself after failed payments and sends no
  webhook for it, so the local row stayed `active` for good. Other errors still
  raise and leave the row unchanged.
- A mandate that is still `pending` when its first payment is paid is now
  re-fetched by `MolliePay::RefreshPendingMandateJob` until Mollie reports it
  `valid` or `invalid`, for 10 attempts over roughly four hours. Mollie sends no
  webhook for that change, so with iDEAL the mandate stayed `pending` and
  `on_mollie_mandate_created` never fired. Mandates already stuck `pending`
  before this release are not picked up on their own; enqueue them once with
  `MolliePay::Mandate.pending.find_each { |m| MolliePay::RefreshPendingMandateJob.perform_later(m) }`.
- `on_mollie_mandate_created` fires once per mandate when two jobs see it turn
  `valid` at the same time, and a late `pending` answer from Mollie no longer
  replaces a stored `valid`. `mandated_at` is set once.
- Subscriptions and refunds are fetched and created through the endpoints Mollie
  has for them. `Subscription#mollie_record` and `sub_` webhooks used
  `GET /v2/subscriptions/:id`, and `Refund#mollie_record`, `re_` webhooks and
  `mollie_refund` used `/v2/refunds`. Mollie has none of these, so the reads
  answered 404 (and the webhook job discarded the update) and refunds could not
  be created. They now use `/v2/customers/:id/subscriptions/:id` and
  `/v2/payments/:id/refunds`.
- The `webmock_mollie_refund_create` helper stubs
  `POST /v2/payments/:payment_id/refunds` and takes an optional `payment_id:`.
  `stub_mollie_refund_create` stubs `Mollie::Payment::Refund.create`.
- A hook that raises is now called again. Each `on_mollie_*` hook triggered by
  a webhook runs in `MolliePay::NotifyBillableJob`, enqueued after the record is
  saved, and that job retries the hook (polynomial backoff, 5 attempts). Before,
  the webhook job retried, found the status already saved, and skipped the hook,
  so a failed `on_mollie_first_payment_paid` left a paid customer without a
  subscription.

### Migration Required
- Run `bin/rails mollie_pay:install:migrations db:migrate` **before deploying
  updated workers**. This release adds three migrations:
  - `AddSyncVersionToMolliePayTables`: adds `sync_version` (`integer`, default
    `0`, `null: false`) to `mollie_pay_payments`, `mollie_pay_subscriptions`,
    and `mollie_pay_sales_invoices`.
  - `AddCreatedAtMollieToMolliePayPayments`: adds `created_at_mollie`
    (`datetime`) to `mollie_pay_payments`.
  - `AddMandateToMolliePayPayments`: adds `mandate_id` (`string`, nullable,
    foreign key to `mollie_pay_mandates` with `on_delete: :nullify`) to
    `mollie_pay_payments`.

## [0.9.0] - 2026-11-19

### Added
- Billink (buy now, pay later) support. `mollie_pay_once` accepts `lines:`,
  `billing_address:`, `shipping_address:`, `capture_mode:` and `locale:`; line
  money fields are converted from `BigDecimal` to Mollie's wire format by the new
  `MolliePay.build_payment_params`.
- `mollie_capture(payment, amount: nil)` and `mollie_release_authorization(payment)`
  on `Billable` for authorized (manual-capture) payments, guarded by the live
  Mollie status and raising `MolliePay::PaymentNotAuthorized` otherwise.
- `MolliePay::Payment.authorized` scope.
- Test helpers `stub_mollie_capture_create`, `stub_mollie_payment_release_authorization`,
  `fake_mollie_capture`, a `fixture:` keyword on `webmock_mollie_payment_get`, and
  the `payment_billink.json` fixture.
- Pay by Bank (`paybybank`) is documented and tested as a first payment method
  for `mollie_pay_first`. See `docs/mandates.md`.

### Changed
- **Breaking:** `MolliePay::SalesInvoice::STATUS_CANCELED` and
  `Mollie::SalesInvoice::STATUS_CANCELED` are now `"cancelled"`, the spelling
  Mollie's API returns. The old value `"canceled"` matched no API response and is
  no longer a valid sales invoice status. `canceled?` keeps its name.

### Fixed
- A mandate Mollie reported as `pending` when its first payment was already paid
  stayed pending locally, so `mollie_subscribe` kept raising `MandateRequired`.
  It is now re-fetched on later webhooks for that payment, and
  `on_mollie_mandate_created` fires when it turns `valid`.
- `MolliePay::SalesInvoice` accepts every status Mollie returns: `issuing`,
  `pending-payment`, `overdue`, `payment-reversed`, `cancelled`, `expired` and
  `failed` raised `ActiveRecord::RecordInvalid`, in `mollie_create_sales_invoice`
  after the invoice already existed at Mollie.
- `MolliePay::Refund` accepts the `canceled` status, which raised
  `ActiveRecord::RecordInvalid` in `Refund.record_from_mollie`.

## [0.8.0] - 2026-11-19

### Changed
- **Breaking:** Money columns are `decimal(15,4)` instead of text, following the
  engine-family money rule (ADR 006). Amounts are still `BigDecimal` in Ruby.
- Amounts must be finite, at most a hundred million (`MolliePay::MAX_AMOUNT`)
  and at most four decimals. A stored amount beyond that is invalid, and sending
  one raises `MolliePay::InvalidAmount`. Nothing is rounded to fit.

### Removed
- **Breaking:** The registered `:money` attribute type and
  `MolliePay::DecimalMoneyType`. A host that used `attribute :x, :money` on its
  own column changes that column to `decimal(15,4)` and drops the attribute line.

### Fixed
- Amounts sent to Mollie are rounded half up in `BigDecimal`. They went through
  `format("%.2f", ...)`, which converts to a Float and rounds ties to even, so
  `10.125` was sent as `"10.12"` instead of `"10.13"`. Whole-cent amounts are
  unaffected.
- Zero-decimal currencies (`JPY`, `ISK`) are sent without decimals (`"1000"`).

### Added
- `MolliePay.mollie_amount(amount, currency:)`, the single conversion to Mollie's
  wire format.

### Migration Required
- Run `bin/rails mollie_pay:install:migrations db:migrate`. The new migration
  `ChangeMolliePayMoneyToDecimal` alters every money column in place and SQLite
  converts the stored text amounts.

## [0.7.0] - 2026-07-14

### Changed
- **Breaking:** Adopt the engine-family charter — primary keys are now UUIDv7 strings.
  Every model gets a `:string` PK via the new `MolliePay::HasUuid` concern
  (`SecureRandom.uuid_v7`, `before_create`, included through
  `MolliePay::ApplicationRecord`). All foreign-key and polymorphic `*_id` columns
  (`owner_id`, `customer_id`, `subscription_id`, `payment_id`) are now `:string`.
- **Breaking:** Require Ruby `>= 3.3` (`SecureRandom.uuid_v7`).

### Added
- `MolliePay::HasUuid` concern (copied family convention per the engine-family charter).
- `AGENTS.md` links the engine-family charter and records the UUIDv7 PK rule and the
  Mollie webhook as the one allowed mountable exception to the headless rule.

### Migration Required
- Greenfield PK reset: integer PKs become UUIDv7 string PKs with **no data migration**
  (per ADR 003). A fresh install needs no extra step. An existing database must be
  recreated — there is no integer-to-uuid backfill.

## [0.6.0] - 2026-07-13

### Changed
- **Breaking:** All monetary amounts are now exact `BigDecimal` instead of integer
  cents, across the public interface and storage. Pass amounts as `BigDecimal`
  (e.g. `BigDecimal("25.00")`) to `mollie_pay_once`, `mollie_pay_first`,
  `mollie_subscribe`, `mollie_swap_subscription`, `mollie_refund`,
  `MolliePay.payment_methods`, and sales-invoice `unit_price`. Every model amount
  attribute now returns `BigDecimal`.
- Money columns are stored as TEXT-affinity `:string` and cast via a registered
  `:money` type (`MolliePay::DecimalMoneyType`); never `:decimal` (SQLite NUMERIC
  affinity stores REAL/float and loses precision). Conversion to Mollie's decimal
  string wire format happens only at the API boundary.
- `ApplicationRecord.mollie_value_to_cents` renamed to `mollie_value_to_decimal`.

### Removed
- **Breaking:** `amount_decimal` on all models. Use `amount`, which is now `BigDecimal`.

### Migration Required
- Money columns changed from `integer` (cents) to `string` (exact BigDecimal as text).
  This is a greenfield schema change with no data migration, consistent with ADR 003's
  greenfield reset for `mollie_pay`. A fresh install needs no extra step. An existing
  database must either be recreated, or have each money column altered to `string` with
  its values converted from cents to decimal (`amount / 100.0`).

## [0.5.0] - 2026-03-27

### Added
- Sales Invoices API (beta): `MolliePay.create_sales_invoice`, `sales_invoice`,
  `sales_invoices`, `update_sales_invoice`, `delete_sales_invoice`; Billable
  `mollie_create_sales_invoice` and `mollie_mark_invoice_paid`; a `SalesInvoice`
  model synced via `record_from_mollie` with `issued`/`paid`/`overdue` scopes and
  `on_mollie_sales_invoice_issued` / `on_mollie_sales_invoice_paid` hooks.
- Next-Gen Webhooks: `/webhook_events` endpoint with HMAC-SHA256 signature
  verification via `webhook_signing_secret` (accepts an array for rotation).
- Mandates: `mollie_create_mandate` and `mollie_revoke_mandate` for direct SEPA
  Direct Debit mandate management.
- Customer operations: `mollie_update_customer` and `mollie_delete_customer`
  (cascades to local records).
- Subscriptions: `mollie_swap_subscription` for plan upgrade/downgrade via Mollie
  PATCH, firing `on_mollie_subscription_swapped`.
- Payments: `mollie_update_payment` and `mollie_cancel_payment`.
- Payment methods: `MolliePay.payment_methods` and `MolliePay.payment_method`
  (read-only listing with optional amount/currency/locale filters).
- Chargebacks: a `Chargeback` model with automatic detection via payment webhooks
  and `on_mollie_chargeback_received` / `on_mollie_chargeback_reversed` hooks.
- Mollie API idempotency keys on all POST requests.

### Changed
- Test fixtures aligned with real Mollie API responses (camelCase JSON).
- Dependency bumps: sqlite3, webmock.

### Documentation
- SEPA mandate consent and compliance guide (`docs/mandates.md`).
- README slimmed with reference content moved into `docs/`.

## [0.4.0] - 2026-03-17

### Changed
- **Breaking:** Removed `WebhookEvent` model and `mollie_pay_webhook_events` table.
  The controller now validates and enqueues `ProcessWebhookJob` directly with the
  `mollie_id` — no intermediate database record. Processing logic moved into the
  job. Domain models own state, ActiveJob owns retries.
- `ProcessWebhookJob` accepts `mollie_id` string instead of `event_id` integer

### Fixed
- Webhook status transitions: Mollie sends multiple webhooks per resource ID
  (e.g., `authorized` then `paid`). The old unique index on `webhook_events`
  silently dropped subsequent webhooks, leaving payments stuck
- `Payment.record_from_mollie` and `Refund.record_from_mollie` now rescue
  `RecordNotUnique` on concurrent INSERT race (matching existing Subscription)
- `ProcessWebhookJob` discards `ActiveRecord::RecordNotFound` instead of retrying
  5 times for locally unknown subscription/refund IDs

### Migration Required
- Run `rails mollie_pay:install:migrations && rails db:migrate` to drop the
  `mollie_pay_webhook_events` table

## [0.3.0] - 2026-03-17

### Added
- Named subscriptions: `name` column on subscriptions (default: `"default"`)
  enables multiple concurrent subscriptions per customer
- `name:` keyword argument on `mollie_subscribe`, `mollie_cancel_subscription`,
  `mollie_subscribed?`, and `mollie_subscription` (default: `"default"`)
- `Subscription::ACTIVE_STATUSES` constant for pending/active status checks
- `named` scope on Subscription model
- Partial unique index on `[customer_id, name]` WHERE status IN
  ('pending', 'active') — database-level idempotency guarantee
- Race condition handling: orphaned Mollie subscriptions are canceled when
  `RecordNotUnique` is raised during concurrent creates
- Subscription name stored in Mollie metadata for webhook recovery

### Migration Required
- Run `rails mollie_pay:install:migrations && rails db:migrate` for the
  `name` column and partial unique index on subscriptions

## [0.2.0] - 2026-03-17

### Added
- `has_many :mollie_subscriptions`, `:mollie_payments`, `:mollie_mandates` through
  associations on Billable concern
- `start_date:` optional parameter on `mollie_subscribe` — defer first subscription
  charge when first payment covers the first period
- `method:` parameter on `mollie_pay_first` and `mollie_pay_once` — specify Mollie
  payment method (`"ideal"`, `"creditcard"`, etc.)
- `metadata:` pass-through parameter on `mollie_pay_first` and `mollie_pay_once` —
  arbitrary hash forwarded to the Mollie API
- Idempotency guard on `mollie_subscribe` — returns existing subscription if one is
  pending or active
- Tutorial Parts 6-8 (payment method selection, through associations, production
  hardening)

### Fixed
- `Payment.record_from_mollie` now links recurring payments to parent subscription
  via `subscription_id`
- Webhook event deduplication: database unique index on `mollie_id` +
  `RecordNotUnique` rescue replaces application-level check

### Changed
- State query methods (`mollie_subscribed?`, `mollie_subscription`, `mollie_mandated?`,
  `mollie_mandate`) use `has_many :through` associations instead of manual customer
  delegation
- Removed manual `mollie_payments` method from Billable — replaced by identical
  `has_many :through` association (no host app changes needed)

### Migration Required
- Run `rails mollie_pay:install:migrations && rails db:migrate` for unique index on
  `mollie_pay_webhook_events.mollie_id`

## [0.1.0] - 2026-03-01

Initial release.
