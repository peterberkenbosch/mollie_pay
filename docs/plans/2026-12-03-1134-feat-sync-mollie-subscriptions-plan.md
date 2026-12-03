---
title: Sync Mollie Subscriptions Stopped Outside Webhooks - Plan
type: feat
date: 2026-12-03
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Sync Mollie Subscriptions Stopped Outside Webhooks - Plan

## Goal Capsule

- **Objective:** Host applications learn when Mollie stops, suspends, or completes a subscription—and capture recurring payments whose webhooks were missed—so `mollie_subscribed?` and `on_mollie_subscription_*` hooks reflect Mollie's state without each host building its own sync loop.
- **Means:** Add a model-level single-subscription sync backed by two focused ActiveJob classes—a scheduled sweep job and a per-subscription worker—that fetch through Mollie's customer-nested endpoints and persist through existing `Syncable` write paths (`KTD1`, `KTD2`).
- **Authority hierarchy:** Product behavior follows the Requirements (`R1`–`R10`); implementation mechanisms follow the Key Technical Decisions (`KTD1`–`KTD7`) within those constraints; `AGENTS.md` non-negotiable engine rules override convenience.
- **Execution profile:** Single pull request on a fresh feature branch from `master`, independent of PR #172, with no database migration required.
- **Stop conditions:** Stop if any Mollie API v2 response field or `mollie-api-ruby 4.19.1` behavior contradicts verified assumptions, or if `bin/rails test` or `bin/rubocop` fails without a clean fix.
- **Completion owner:** `ce-work` implements and verifies all units locally; downstream review and shipping publish the PR and leave merging to the user.

---

## Product Contract

### Summary

Ship a scheduled subscription sync in `mollie_pay` that walks locally running subscriptions (`pending` and `active`), reconciles their payments and statuses from Mollie so hooks fire, marks subscriptions returning `404 Not Found` as `canceled` locally, and documents how host applications schedule it in production.

### Problem Frame

Mollie does not send webhooks for subscription lifecycle status changes. When Mollie stops a subscription on its own—after exhausting recurring payment retries, on immediate bank-reason failures, on mandate invalidation, or upon reaching `times`—the engine receives no `sub_` webhook. Local `MolliePay::Subscription` rows remain `active`, `mollie_subscribed?` continues returning `true`, and `on_mollie_subscription_canceled`, `on_mollie_subscription_suspended`, and `on_mollie_subscription_completed` never fire. Recurring payments whose `tr_` webhooks were missed also go unrecorded. Every host application currently has to write and maintain its own nightly sync script, and neither `README.md` nor `docs/tutorial.md` explains that scheduled polling is required.

### Requirements

**Subscription status and 404 reconciliation**

- R1. Walking subscriptions to sync selects every local `MolliePay::Subscription` whose `status` is in `MolliePay::Subscription::ACTIVE_STATUSES` (`pending` and `active`).
- R2. Syncing a subscription fetches its current state from Mollie via the customer-nested endpoint (`GET /v2/customers/{customerId}/subscriptions/{id}`) and records it through `Subscription.record_from_mollie` so status transitions enqueue `on_mollie_subscription_canceled`, `on_mollie_subscription_suspended`, or `on_mollie_subscription_completed` via `NotifyBillableJob`.
- R3. When Mollie answers `404 Not Found` (`Mollie::ResourceNotFoundError`) for the subscription fetch itself, the engine marks that subscription `canceled` locally (setting `canceled_at` once via `COALESCE`) and enqueues `on_mollie_subscription_canceled` via `NotifyBillableJob` only if the update transitioned the row.
- R4. A `404 Not Found` returned by any secondary HTTP call (such as listing subscription payments, fetching chargebacks, or fetching mandates) must never cancel the subscription.

**Payment reconciliation**

- R5. When the subscription fetch succeeds (`200 OK`), syncing walks all pages of that subscription's payments (`GET /v2/customers/{customerId}/subscriptions/{id}/payments`) and records new or changed payments through `Payment.record_from_mollie` so missed recurring payments and payment hooks (`on_mollie_subscription_charged`, `on_mollie_payment_failed`, etc.) are captured.
- R6. Unchanged, already-converged local payments are skipped without writing to the database, and concurrent payment updates from `tr_` webhooks are never regressed by a stale payment-list snapshot.

**Scheduling, isolation, and concurrency safety**

- R7. The engine provides a schedulable entry-point job that fans out one isolated job per subscription in `ACTIVE_STATUSES` on the sweep job's own queue (`queue_name`, defaulting to `:default`), so one subscription's transient error retries independently without blocking other subscriptions and high-volume hosts can isolate sync traffic from `:default` webhooks.
- R8. Every sync run respects the engine's SQLite and concurrency invariants: no database transaction or lock spans any Mollie HTTP call, `sync_version` prevents stale overwrites on concurrent swaps or cancellations, and mid-flight local record deletion discards cleanly without resurrecting rows.

**Documentation**

- R9. `README.md` and `docs/tutorial.md` (Production hardening and deployment checklist) document why Mollie requires scheduled subscription syncing, show how to schedule the engine's sync job, note `ACTIVE_STATUSES` scope, and warn against running the sync with a mismatched `test_`/`live_` API key.
- R10. `docs/webhooks.md`, `docs/api.md`, `CHANGELOG.md`, and `AGENTS.md` are updated so no shipped documentation contradicts the fact that Mollie sends no webhooks for subscription status changes.

### Acceptance Examples

- AE1. Covers R1, R2, R5. **Given** an `active` local subscription that Mollie canceled after a failed recurring payment whose `tr_` webhook was missed, **when** the sync runs, **then** the failed payment is persisted and linked to the subscription (enqueuing `on_mollie_payment_failed`) before the subscription transitions to `canceled` with `canceled_at` set and enqueues `on_mollie_subscription_canceled`, and `mollie_subscribed?` returns `false`.
- AE2. Covers R3. **Given** an `active` local subscription for which `GET /v2/customers/{customerId}/subscriptions/{id}` returns HTTP `404`, **when** the sync runs, **then** the subscription becomes `canceled` with `canceled_at` set, `NotifyBillableJob` is enqueued once for `:on_mollie_subscription_canceled`, and the payments endpoint is not called.
- AE3. Covers R4. **Given** an `active` local subscription whose `GET subscription` returns `200 OK` (`active`) while `GET .../payments` returns HTTP `404`, **when** the sync runs, **then** the error propagates for job retry and the subscription remains `active` with no cancellation hook enqueued.
- AE4. Covers R3, R8. **Given** an `active` local subscription that is concurrently canceled via `mollie_cancel_subscription` or moved to `completed` while a sync fetch is in flight and receives HTTP `404`, **when** the 404 handler runs, **then** an already-`canceled` row preserves its original `canceled_at` and fires zero hooks, and a `completed` row remains `completed` with zero hooks.
- AE5. Covers R5, R6, R8. **Given** an `active` subscription with 260 payments across two Mollie pages where 259 are already persisted and unchanged while 1 is newly failed (and another `paid` payment receives a concurrent refund webhook mid-fetch), **when** the sync runs, **then** both pages are fetched, the 259 unchanged payments are not rewritten, the concurrent refund amount is preserved, and the newly failed payment is inserted and enqueues `on_mollie_payment_failed`.
- AE6. Covers R1, R7. **Given** two `active` subscriptions, one `pending` subscription, one `suspended` subscription, and one `canceled` subscription, **when** `MolliePay::SyncSubscriptionsJob.perform_now` runs, **then** it enqueues exactly three `MolliePay::SyncSubscriptionJob` jobs (the two `active` and one `pending` subscriptions) and skips `suspended` and `canceled`.

### Scope Boundaries

- **No bundled scheduler or `recurring.yml`:** The engine stays headless and dependency-free (`AGENTS.md`); hosts schedule `MolliePay::SyncSubscriptionsJob` with Solid Queue, cron, Sidekiq-Cron, or GoodJob.
- **No database migrations:** Existing tables (`mollie_pay_subscriptions`, `mollie_pay_payments`) already carry `status`, `canceled_at`, `sync_version`, `created_at_mollie`, and `subscription_id` indexes.
- **No automatic re-polling of `suspended` subscriptions (considered and not built):** `Subscription::ACTIVE_STATUSES` is `%w[ pending active ]` matching issue #143 and the unique partial index `idx_mollie_subs_unique_active_per_customer_name` (`WHERE status IN ('pending', 'active')`). Walking `suspended` subscriptions automatically would poll abandoned suspended rows indefinitely and raise `ActiveRecord::RecordNotUnique` whenever Mollie reactivates an old suspended subscription after a customer created a replacement subscription with the same `name`. Hosts that need to check a specific suspended subscription can enqueue `MolliePay::SyncSubscriptionJob.perform_later(subscription)` directly. Evidence that would change this call: a requirement to reconcile mandate-recovery reactivations automatically with defined conflict policy on same-name replacement subscriptions.
- **No custom rate-limiter or job staggering configuration (considered and not built):** Per-subscription jobs inherit `retry_on StandardError, wait: :polynomially_longer, attempts: 5`, which recovers from Mollie `429` responses without adding unrequested configuration knobs; hosts with thousands of active subscriptions can constrain worker concurrency at their queue layer. Evidence that would change this call: observed sustained `429` retry exhaustion under standard host queue concurrency.
- **No `test_`/`live_` mode column or 404 error-message parsing (considered and not built):** `mollie_pay_subscriptions` does not store Mollie's `mode`, and parsing Mollie's human-readable 404 `detail` text is brittle and cannot safely distinguish a genuinely deleted customer from a cross-mode lookup. Documenting the mismatch hazard loudly in production docs and logging `[MolliePay]` warnings on 404 cancellations is the right bound without a schema migration. Evidence that would change this call: a future request to store `mode` on synced records.
- **No pagination cycle detection (considered and not built):** Mollie's cursor-paginated payments endpoint advances monotonically to `_links.next: null`, so tracking seen `next` URLs has no traced failure mode here and adds no lock-in inside a private loop; the plan keeps only the verified `mollie-api-ruby 4.19.1` `page.nil?` and `page.links&.dig("next", "href")` guards. Evidence that would change this call: observed duplicate cursor links from Mollie's API.
- **No non-subscription reconciliation:** Syncing one-off payments, refunds, sales invoices, or standalone mandates is out of scope.

#### Deferred to Follow-Up Work

- **Mandate reconciliation on `suspended` transitions:** When Mollie suspends a subscription due to an invalid mandate, reconciling the customer's mandates via `Mandate.record_from_mollie_mandate` (so `mollie_mandated?` also flips to `false`) is deferred to a dedicated follow-up issue outside #143's scope.

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Name the model method `Subscription#sync_with_mollie` and avoid `Subscription.sync_from_mollie`.** `MolliePay::Syncable` (`app/models/concerns/mollie_pay/syncable.rb`) already defines the public class method `sync_from_mollie(record, target_status:, ...)` mixed into `MolliePay::Subscription` and asserted in `test/models/mollie_pay/syncable_test.rb`. Naming the single-record sync `Subscription#sync_with_mollie(expected_version: Syncable::UNTRACKED)` avoids any collision or class/instance signature ambiguity while keeping all domain sync behavior on the model (`AGENTS.md`: no service objects).
- KTD2. **Use a coordinator + per-subscription job pair (`SyncSubscriptionsJob` → `SyncSubscriptionJob`).** `MolliePay::SyncSubscriptionsJob` walks `Subscription.where(status: Subscription::ACTIVE_STATUSES).find_each` (supported by UUIDv7 string PKs) and enqueues `MolliePay::SyncSubscriptionJob.set(queue: queue_name).perform_later(subscription)` with zero HTTP calls, preserving the default `:default` queue while letting hosts isolate sync traffic onto a dedicated queue in their scheduler. `MolliePay::SyncSubscriptionJob` owns per-subscription `with_stale_sync_retry`, `retry_on StandardError` (5 attempts, polynomial backoff), `retry_on MolliePay::StaleSyncError` (2 attempts, declared **after** `StandardError` per Rails `rescue_from` reverse-matching), and `discard_on ActiveJob::DeserializationError` (with **no** `discard_on Mollie::ResourceNotFoundError`). Inside `with_stale_sync_retry`, it re-fetches `Subscription.includes(customer: :owner).find(subscription.id)` so retries never replay a stale in-memory GlobalID `sync_version`, and rescues `ActiveRecord::RecordNotFound` for mid-flight deletions.
- KTD3. **Update `Subscription#mark_canceled!` to yield on `rows == 1` for atomic 404 cancellation.** Changing `Subscription#mark_canceled!` (`app/models/mollie_pay/subscription.rb`) to capture `updated = conditional_sync_update!(...)` and `yield self if updated && block_given?` matches `Subscription#record_swap!` and `SalesInvoice#mark_paid!`, leaves `Billable#mollie_cancel_subscription` unchanged (no block passed), sets `canceled_at` via `COALESCE`, bumps `sync_version`, blocks `completed -> canceled` regression, and ensures only the single writer that transitioned the row enqueues `NotifyBillableJob` via `notify_billable(status: "canceled")`.
- KTD4. **Sync subscription payments before calling `Subscription.record_from_mollie`, scoping `rescue Mollie::ResourceNotFoundError` strictly to `mollie_record` and guarding mid-flight deletion.** Fetching `ms = mollie_record` first inside a narrow `rescue Mollie::ResourceNotFoundError` ensures only a missing subscription cancels the row. Immediately after `200 OK`—before snapshotting payments or calling `ms.payments`—raise `ActiveRecord::RecordNotFound` unless `self.class.exists?(id: id)` so a locally destroyed subscription (whose payments had `subscription_id` nullified via `dependent: :nullify`) never triggers payment writes or hooks, and repeat that check before `Subscription.record_from_mollie` when `expected_version` is `Syncable::UNTRACKED` so direct callers cannot resurrect a deleted row (tracked calls already enforce `guard_mid_flight_deletion!`). On `200 OK`, syncing payments before `Subscription.record_from_mollie(ms, expected_version:)` guarantees missed failed payments are persisted before `on_mollie_subscription_canceled` runs and leaves the subscription in `ACTIVE_STATUSES` if `ms.payments` fails transiently so retries and future sweeps recover it.
- KTD5. **Use `ms.payments(limit: 250)` with nil-safe pagination.** `mollie-api-ruby 4.19.1` has no `Mollie::Customer::Subscription::Payment` class; `Mollie::Subscription#payments(options = {})` is the sole SDK path to `GET /v2/customers/{customerId}/subscriptions/{id}/payments` (verified compatible with `MolliePay::RequestSignature`). Guard `return if page.nil?` (when `_links["payments"]` is absent) and guard `page.links&.dig("next", "href").present?` before calling `page.next` (`Mollie::List#next` raises `NoMethodError` when `links` is `nil`).
- KTD6. **Skip converged local payments and pass `expected_version:` with single-payment `StaleSyncError` recovery.** Before calling `ms.payments(limit: 250)`, snapshot `payments.index_by(&:mollie_id)` for the subscription. Add `Payment.synced_with_mollie?(payment, mp, customer:)` reusing `Payment::STATUSES`, `Syncable.strictly_stale?`, `Payment.mollie_attributes`, `Payment.mollie_coalesce_attributes`, `Syncable.attributes_match?`, and `Syncable.coalesce_attributes_settled?` (always returning `false` for unknown statuses or paid first payments so validation and pending-mandate refresh stay intact). Skip converged payments with zero SQL writes; for new or changed payments, call `Payment.record_from_mollie(mp, expected_version: local_payment&.sync_version)`, and on `MolliePay::StaleSyncError` re-fetch only that single payment via `Mollie::Payment.get(mp.id)` inside `ApplicationRecord.uncached` (up to `ApplicationJob::MAX_SYNC_ATTEMPTS` = 3 attempts) reading fresh `Payment.where(mollie_id: mp.id).pick(:sync_version)`.
- KTD7. **Keep `mollie_fixture("subscription", ...)` `_links` consistent with overridden `id` and `customer_id`, and preserve leading underscores in `TestHelper#camelize`.** `lib/mollie_pay/test_fixtures/subscription.json` hardcodes `cst_test1234AB`/`sub_test1234AB` in `_links.self`, `_links.customer`, and `_links.payments`, while `TestHelper#camelize` currently turns `:_links` into `"Links"` because `"_links".split("_")` drops the leading underscore. Fixing `TestHelper#camelize` to preserve leading underscores (so `:_links` and `:_embedded` map to `"_links"` and `"_embedded"`) and rewriting subscription `_links` URLs from the merged `customerId` and `id` (when `:_links` is not explicitly overridden) lets WebMock tests exercise real `ms.payments` URLs and explicit `_links` edge cases cleanly.

### High-Level Technical Design

```mermaid
flowchart TB
  Sched["Host Scheduler (Solid Queue / cron)"] --> Sweep["SyncSubscriptionsJob#perform"]
  Sweep -->|"Subscription.where(status: ACTIVE_STATUSES).find_each"| Enq["SyncSubscriptionJob.set(queue: queue_name).perform_later(sub)"]
  Enq --> Worker["SyncSubscriptionJob#perform(sub)"]
  Worker -->|"with_stale_sync_retry (ApplicationRecord.uncached)"| Reload["Reload Subscription + customer + owner, read sync_version"]
  Reload -->|"RecordNotFound"| Discard["Log & return cleanly"]
  Reload --> Fetch["GET /v2/customers/:cst/subscriptions/:sub (narrow 404 rescue)"]
  Fetch -->|"404 ResourceNotFoundError"| MarkCancel["mark_canceled! { notify_billable(status: 'canceled') }"]
  MarkCancel -->|"rows == 1"| CancelHook["NotifyBillableJob(:on_mollie_subscription_canceled)"]
  MarkCancel -->|"rows == 0 (already canceled/completed)"| Done404["No-op, no hook"]
  Fetch -->|"200 OK (ms)"| Exists["Verify Subscription.exists?(id: id)"]
  Exists -->|"false (RecordNotFound)"| Discard
  Exists -->|"true"| Snap["Snapshot subscription.payments by mollie_id"]
  Snap --> PayLoop["Walk ms.payments(limit: 250) + nil-safe links.next"]
  PayLoop -->|"converged or strictly_stale"| SkipPay["Skip (0 SQL writes)"]
  PayLoop -->|"new or changed"| RecPay["Payment.record_from_mollie(mp, expected_version: local&.sync_version)"]
  RecPay -->|"StaleSyncError"| RefetchPay["Uncached single-payment Mollie::Payment.get(mp.id) retry (max 3)"]
  PayLoop -->|"pages done"| RecSub["Subscription.record_from_mollie(ms, expected_version:)"]
  RecSub -->|"transitioned"| SubHook["NotifyBillableJob(:on_mollie_subscription_canceled/_suspended/_completed)"]
  RecSub -->|"StaleSyncError"| Reload
```

### Assumptions

Because this plan was generated in non-interactive pipeline mode, the following un-validated bets are recorded explicitly for review:

- A1. **Synced statuses follow issue #143 literally (`ACTIVE_STATUSES = %w[ pending active ]`).** `suspended` subscriptions are excluded from the automatic sweep to match the partial unique index and avoid polling abandoned suspended records indefinitely; hosts may enqueue `SyncSubscriptionJob.perform_later(sub)` explicitly when needed.
- A2. **Two focused ActiveJob classes (`SyncSubscriptionsJob` + `SyncSubscriptionJob`) plus `Subscription#sync_with_mollie`** are preferred over a single sequential batch job so transient Mollie errors (`5xx`, `429`, timeouts) retry per subscription without skipping tail records or repeating earlier subscriptions.
- A3. **Payments are synced before `Subscription.record_from_mollie`** so host `on_mollie_subscription_canceled` hooks observe missed failed payments in `subscription.payments`, accepting the brief millisecond window where a `pending -> active` subscription's first missed `on_mollie_subscription_charged` job is enqueued just before `subscription.status` updates to `"active"`.
- A4. **All payment pages (`limit: 250`) are walked per subscription** rather than capping at page 1, because converged-skip eliminates repeated DB writes while ensuring long-running high-frequency subscriptions never miss older unrecorded payments.
- A5. **First-time adoption on unbackfilled subscriptions:** If a host migrated existing Mollie subscriptions without backfilling historical `mollie_pay_payments`, the first sync inserts those historical payments and enqueues their payment hooks; documentation notes this under idempotent hooks and first-run behavior.

### Risks & Dependencies

- **Mismatched `test_`/`live_` API key mass-cancellation:** Querying live subscriptions with a `test_` API key returns `404` for every subscription, canceling them locally and enqueuing `on_mollie_subscription_canceled`. Mitigated by explicit warnings in `README.md` and `docs/tutorial.md` and warning logs on every 404 cancellation.
- **Wrong URL or broad 404 rescue:** A top-level `Mollie::Subscription.get` call or rescuing `ResourceNotFoundError` around `ms.payments` / `Chargeback.sync_for_payment` would cancel live subscriptions on 404. Mitigated by `KTD4`, `test/lib/mollie_pay/sdk_resource_paths_test.rb`, and WebMock URL-pinned tests.
- **Stale GlobalID `sync_version` retry loop:** Reading `subscription.sync_version` from the deserialized ActiveJob argument instead of reloading inside `with_stale_sync_retry` would fail every retry attempt. Mitigated by `KTD2` and a mid-fetch concurrent `mollie_swap_subscription` test.
- **`mollie-api-ruby 4.19.1` SDK quirks:** `ms.payments` returns `nil` when `_links.payments` is absent; `Mollie::List#next` raises `NoMethodError` if `links` is `nil`. Mitigated by `KTD5` and dedicated edge-case tests.
- **Prerequisite #135:** Already shipped on `master` (PR #145, `Mollie::Customer::Subscription.get`). No blocking dependencies remain.

### Sources & Research

- GitHub issue #143 ("Sync subscriptions Mollie stops by itself, since it sends no webhook for them") and closed prerequisite #135.
- `app/models/mollie_pay/subscription.rb` (`ACTIVE_STATUSES`, `ALLOWED_FROM`, `record_from_mollie`, `mark_canceled!`, `record_swap!`, `mollie_record`, `notify_billable`).
- `app/models/mollie_pay/payment.rb` (`record_from_mollie`, `mollie_attributes`, `mollie_coalesce_attributes`, `TRACKED_AMOUNT_FIELDS`, `TIMESTAMP_COLUMNS`).
- `app/models/concerns/mollie_pay/syncable.rb` (`sync_from_mollie`, `strictly_stale?`, `attributes_match?`, `coalesce_attributes_settled?`, `conditional_sync_update!`).
- `app/jobs/mollie_pay/application_job.rb`, `app/jobs/mollie_pay/process_webhook_job.rb`, `app/jobs/mollie_pay/refresh_pending_mandate_job.rb`.
- `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`, `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`, `docs/solutions/logic-errors/hook-lost-when-webhook-job-retries-after-save.md`.
- `mollie-api-ruby 4.19.1` gem source (`lib/mollie/subscription.rb`, `lib/mollie/list.rb`, `lib/mollie/client.rb`) and Mollie API v2 Reference (`Get subscription`, `List subscription payments`).

---

## Implementation Units

### U1. Subscription 404 cancellation gating, payment convergence check, and subscription fixture link consistency

- **Goal:** Prepare the three foundational model/test-helper building blocks: block-yielding `Subscription#mark_canceled!`, `Payment.synced_with_mollie?`, and dynamic `_links` rewriting in `TestHelper#mollie_fixture` for subscription fixtures.
- **Requirements:** R3, R6, R8.
- **Dependencies:** None.
- **Files:**
  - Modify: `app/models/mollie_pay/subscription.rb`
  - Modify: `app/models/mollie_pay/payment.rb`
  - Modify: `lib/mollie_pay/test_helper.rb`
  - Test: `test/models/mollie_pay/subscription_test.rb` (catches `mark_canceled!` SQL gating, `canceled_at` preservation, and `completed` protection; misses job retry wiring covered in U3)
  - Test: `test/models/mollie_pay/payment_test.rb` (catches converged-skip parity across statuses, tracked amounts, coalesce timestamps, and unknown statuses; misses HTTP pagination covered in U2)
  - Test: `test/lib/mollie_pay/test_helper_test.rb` (catches `mollie_fixture("subscription", ...)` `_links` URL rewriting and explicit `_links` preservation)
- **Approach:**
  1. Update `Subscription#mark_canceled!` per `KTD3` so it yields `self` only when `conditional_sync_update!` matched 1 row, still returning `self` in all cases.
  2. Add `Payment.synced_with_mollie?(payment, mp, customer:)` per `KTD6`, guarding `STATUSES.include?(mp.status)` and `!payment.first_payment?` (when `mp.status == "paid"`), returning `true` when `strictly_stale?(payment.status, mp.status)` or when `payment.status == mp.status`, `attributes_match?`, and `coalesce_attributes_settled?` all hold.
  3. Update `TestHelper#camelize` and `TestHelper#mollie_fixture` per `KTD7` so leading underscores are preserved (`:_links` → `"_links"`, `:_embedded` → `"_embedded"`) and `"subscription"` fixtures rewrite `_links.self.href`, `_links.customer.href`, and `_links.payments.href` using the merged `customerId` and `id` unless the caller passed an explicit `:_links` override.
- **Execution note:** Implement model helpers test-first so every convergence edge case is pinned before U2 wires them into HTTP sync.
- **Patterns to follow:** `Subscription#record_swap!` (`app/models/mollie_pay/subscription.rb`), `SalesInvoice#mark_paid!` (`app/models/mollie_pay/sales_invoice.rb`), `Syncable#resolve_sync_miss` (`app/models/concerns/mollie_pay/syncable.rb`).
- **Test scenarios:**
  - `Subscription#mark_canceled!` on an `active` or `pending` subscription yields `self` once, sets `status` to `"canceled"`, sets `canceled_at`, bumps `sync_version`, and returns `self`.
  - `Subscription#mark_canceled!` on an already-`canceled` subscription does not yield, preserves the original `canceled_at`, and returns `self`.
  - `Subscription#mark_canceled!` on a `completed` subscription does not yield, leaves `status` `"completed"` and `canceled_at` `nil`, and returns `self`.
  - `Subscription#mark_canceled!` called without a block still works identically for `Billable#mollie_cancel_subscription`.
  - `Payment.synced_with_mollie?` returns `true` when status, amount, currency, sequence type, tracked amounts, status timestamp, `created_at_mollie`, and `subscription_id` all match.
  - `Payment.synced_with_mollie?` returns `true` when `mp.status` is `strictly_stale?` relative to `payment.status` (e.g., local `"paid"`, remote `"pending"`).
  - `Payment.synced_with_mollie?` returns `false` when status differs (`pending` → `paid` or `failed`), when a tracked amount (`amount_refunded`, `amount_charged_back`, `amount_captured`, `amount_remaining`) changed (including a chargeback reversal back to `0.00`), when `created_at_mollie` or the status timestamp is `nil` locally while present on `mp`, when `subscription_id` is `nil` locally while present on `mp`, when `mp.status` is unknown/invalid, or when `payment` is a `paid` `"first"` payment.
  - `mollie_fixture("subscription", id: "sub_acme123", customer_id: "cst_acme123")` rewrites `_links.self.href`, `_links.customer.href`, and `_links.payments.href` to use `cst_acme123` and `sub_acme123`, while an explicit `_links:` override replaces `json["_links"]` (not `json["Links"]`) and is preserved untouched.
- **Verification:** Targeted tests for `subscription_test.rb`, `payment_test.rb`, and `test_helper_test.rb` pass with zero RuboCop offenses.

### U2. Subscription#sync_with_mollie model sync

- **Goal:** Implement `MolliePay::Subscription#sync_with_mollie(expected_version: Syncable::UNTRACKED)` to fetch a subscription from Mollie, handle `404 Not Found` safely, reconcile paginated subscription payments with convergence skip and single-payment `StaleSyncError` recovery, and record the subscription state.
- **Requirements:** R2, R3, R4, R5, R6, R8.
- **Dependencies:** U1.
- **Files:**
  - Modify: `app/models/mollie_pay/subscription.rb`
  - Test: `test/models/mollie_pay/subscription_test.rb` (catches exact WebMock Mollie URLs, pagination, 404 scoping, payment-before-subscription ordering, convergence skip, single-payment `StaleSyncError` recovery, and SQLite zero-transaction invariant; misses ActiveJob retry/deserialization wiring covered in U3)
- **Approach:**
  1. Add public instance method `sync_with_mollie(expected_version: Syncable::UNTRACKED)` on `MolliePay::Subscription` (keeping `AGENTS.md` method ordering: public instance methods before `private`, private helpers in caller-before-callee order, expanded conditionals over mid-method guard clauses).
  2. Fetch `ms = mollie_record` inside a narrow `rescue Mollie::ResourceNotFoundError` per `KTD4`: log a `[MolliePay]` warning, call `mark_canceled! { notify_billable(status: "canceled") }`, and return `self` without listing payments.
  3. Immediately after `200 OK`, verify `self.class.exists?(id: id)` per `KTD4` (raising `ActiveRecord::RecordNotFound` if the row was deleted mid-flight), then sync subscription payments via a private helper per `KTD5` and `KTD6`: snapshot `payments.index_by(&:mollie_id)` before calling `ms.payments(limit: 250)`, walk pages checking `page.links&.dig("next", "href").present?`, skip payments where `Payment.synced_with_mollie?` is true, and otherwise call `Payment.record_from_mollie(mp, expected_version: local_payment&.sync_version)` with single-payment uncached `Mollie::Payment.get(mp.id)` retry (up to 3 attempts) on `MolliePay::StaleSyncError`.
  4. When `expected_version.equal?(Syncable::UNTRACKED)`, re-check `self.class.exists?(id: id)` (raising `ActiveRecord::RecordNotFound` if deleted mid-flight), call `Subscription.record_from_mollie(ms, expected_version: expected_version)`, and call `reload` on `self` so both `200 OK` and `404` paths update and return `self` consistently.
- **Execution note:** Pin exact Mollie API v2 URLs with WebMock (`GET /v2/customers/:cst/subscriptions/:sub` and `GET /v2/customers/:cst/subscriptions/:sub/payments?limit=250`) rather than relying only on method stubs.
- **Patterns to follow:** `ProcessWebhookJob#sync_subscription` and `#sync_payment` (`app/jobs/mollie_pay/process_webhook_job.rb`), `Chargeback.sync_for_payment` (`app/models/mollie_pay/chargeback.rb`), `Subscription#mollie_record` (`app/models/mollie_pay/subscription.rb`).
- **Test scenarios:**
  - Covers AE1. Active subscription canceled at Mollie with a missed failed recurring payment: persists the failed payment linked to the subscription (enqueuing `on_mollie_payment_failed`) before marking the subscription `canceled` with `canceled_at` set and enqueuing `on_mollie_subscription_canceled`; `mollie_subscribed?` becomes `false`.
  - Active subscription moved to `suspended` or `completed` at Mollie updates status and enqueues `on_mollie_subscription_suspended` or `on_mollie_subscription_completed`; `pending` subscription moved to `active` updates status without enqueuing a subscription hook.
  - Active subscription with unchanged status and a missed `paid` recurring payment inserts the payment and enqueues `on_mollie_subscription_charged` while keeping the subscription `active`.
  - Covers AE2. HTTP `404` on `GET /v2/customers/:cst/subscriptions/:sub` marks the subscription `canceled`, sets `canceled_at`, enqueues `NotifyBillableJob(:on_mollie_subscription_canceled)` once, and makes no request to `/payments`.
  - Covers AE3. HTTP `404` on `GET /v2/customers/:cst/subscriptions/:sub/payments?limit=250` raises `Mollie::ResourceNotFoundError` and leaves the local subscription `active` with zero cancellation hooks enqueued.
  - Covers AE4. HTTP `404` on subscription GET when the row was concurrently moved to `canceled` (preserves original `canceled_at`, 0 hooks) or `completed` (remains `completed`, 0 hooks).
  - Covers AE5. Multi-page payment response (`_links.next.href` with `?from=tr_...&limit=250`) walks all pages, skips converged local payments (asserting `sync_version` and `updated_at` stay unchanged on converged rows), records new/changed payments, and stops safely when `_links.payments` is absent (`ms.payments` returns `nil`) or when `links` is `nil`.
  - Concurrent `tr_` refund webhook (stale pre-refund skip): local paid payment starts at `amount_refunded: 0.00`, `ms.payments` returns `0.00` while a concurrent webhook updates DB to `10.00` mid-fetch; converged-skip preserves `10.00` with zero SQL writes and no `GET /v2/payments/:id` request.
  - Concurrent `tr_` refund webhook (`StaleSyncError` recovery): local paid payment starts at `amount_refunded: 0.00`, `ms.payments` returns an intermediate partial refund (`5.00`) while a concurrent webhook updates DB to `10.00` (bumping `sync_version`); `Payment.record_from_mollie` raises `StaleSyncError`, re-fetches only `GET /v2/payments/:id` (`10.00`), and preserves `10.00` without clobbering it.
  - Mid-flight local deletion during `mollie_record` (`200 OK`): raises `ActiveRecord::RecordNotFound` before calling `ms.payments`, writing payments, enqueuing hooks, or resurrecting the deleted subscription (both tracked and default `UNTRACKED` callers).
  - Return-value parity: `subscription.sync_with_mollie` reloads and returns `self` on `200 OK` (reflecting updated `status` and `canceled?` on the receiver) as well as on `404`.
  - Unlinked local payment (`subscription_id: nil`) matching a payment returned by `ms.payments` recovers via single-payment re-fetch and links `subscription_id` cleanly.
  - Passing `expected_version:` raises `MolliePay::StaleSyncError` if `mollie_swap_subscription` bumped `sync_version` mid-fetch, without overwriting the swapped amount/interval.
  - Zero-transaction invariant: `MolliePay::ApplicationRecord.connection.open_transactions` stays at baseline during both the subscription GET and payment list GET HTTP calls.
- **Verification:** `subscription_test.rb` and `test/lib/mollie_pay/sdk_resource_paths_test.rb` pass with zero RuboCop offenses.

### U3. SyncSubscriptionsJob and SyncSubscriptionJob

- **Goal:** Add the schedulable sweep job (`MolliePay::SyncSubscriptionsJob`) and isolated per-subscription worker (`MolliePay::SyncSubscriptionJob`) with full ActiveJob retry, discard, and uncached stale-sync retry behavior.
- **Requirements:** R1, R2, R3, R7, R8.
- **Dependencies:** U2.
- **Files:**
  - Create: `app/jobs/mollie_pay/sync_subscriptions_job.rb`
  - Create: `app/jobs/mollie_pay/sync_subscription_job.rb`
  - Test: `test/jobs/mollie_pay/sync_subscriptions_job_test.rb` (catches `ACTIVE_STATUSES` selection and fan-out enqueueing)
  - Test: `test/jobs/mollie_pay/sync_subscription_job_test.rb` (catches uncached GlobalID reload on `StaleSyncError`, retry declaration order, `DeserializationError` discard, mid-flight deletion `RecordNotFound`, 404 cancellation not discarded, and end-to-end `perform_enqueued_jobs` flow)
- **Approach:**
  1. Create `MolliePay::SyncSubscriptionsJob < ApplicationJob` on `:default` queue that iterates `Subscription.where(status: Subscription::ACTIVE_STATUSES).find_each` and enqueues `SyncSubscriptionJob.set(queue: queue_name).perform_later(subscription)`.
  2. Create `MolliePay::SyncSubscriptionJob < ApplicationJob` on `:default` queue per `KTD2`: declare `retry_on StandardError, wait: :polynomially_longer, attempts: 5` first, `retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2` second, and `discard_on ActiveJob::DeserializationError` (no `discard_on Mollie::ResourceNotFoundError`).
  3. Inside `perform(subscription)`, wrap `reloaded = Subscription.includes(customer: :owner).find(subscription.id)` and `reloaded.sync_with_mollie(expected_version: reloaded.sync_version)` in `with_stale_sync_retry`, rescuing `ActiveRecord::RecordNotFound` to log and discard cleanly.
- **Patterns to follow:** `app/jobs/mollie_pay/process_webhook_job.rb`, `app/jobs/mollie_pay/refresh_pending_mandate_job.rb`, `test/jobs/mollie_pay/process_webhook_job_test.rb`, `test/jobs/mollie_pay/refresh_pending_mandate_job_test.rb`.
- **Test scenarios:**
  - Covers AE6. `SyncSubscriptionsJob.perform_now` enqueues one `SyncSubscriptionJob` for every `pending` and `active` subscription (including multiple named subscriptions per customer) on its own `queue_name` (verifying both default `:default` and a custom queue override via `set(queue: :low)`), and skips `suspended`, `canceled`, and `completed` subscriptions.
  - `SyncSubscriptionJob.perform_now(subscription)` syncs status and payments end-to-end through WebMock, enqueuing `NotifyBillableJob` for status changes and running the hook on `Organization` via block-form `perform_enqueued_jobs`.
  - `SyncSubscriptionJob` on HTTP `404` for the subscription cancels locally and enqueues `:on_mollie_subscription_canceled` (confirming `ResourceNotFoundError` is not silently discarded).
  - Concurrent `mollie_swap_subscription` mid-fetch causes `StaleSyncError`; `with_stale_sync_retry` reloads the subscription uncached (reading the bumped `sync_version` instead of the stale GlobalID argument), re-fetches from Mollie, and converges without clobbering the swap.
  - Mid-flight local deletion (both before `200 OK` and before `404`) rescues `ActiveRecord::RecordNotFound` cleanly without resurrecting the row, raising, or enqueuing hooks; pre-perform deletion discards via `ActiveJob::DeserializationError`.
  - Transient `Mollie::RequestError` (500 / 429) retries via `retry_on StandardError` inside block-form `perform_enqueued_jobs` without canceling the subscription.
  - `SyncSubscriptionJob` also works when explicitly enqueued for a `suspended` subscription (e.g., manual host recovery).
- **Verification:** Both new job test files and the full `bin/rails test` suite pass with zero RuboCop offenses.

### U4. Scheduled sync documentation and changelog

- **Goal:** Document scheduled subscription syncing clearly across the README, tutorial production hardening guide, webhooks guide, API reference, changelog, and `AGENTS.md`.
- **Requirements:** R9, R10.
- **Dependencies:** U3.
- **Files:**
  - Modify: `README.md`
  - Modify: `docs/tutorial.md`
  - Modify: `docs/webhooks.md`
  - Modify: `docs/api.md`
  - Modify: `CHANGELOG.md`
  - Modify: `AGENTS.md`
- **Approach:**
  1. In `README.md`, add a concise subsection under `## Webhooks` explaining that Mollie sends no webhooks for subscription status changes, showing how to schedule `MolliePay::SyncSubscriptionsJob` (Solid Queue `config/recurring.yml` example plus generic cron/ActiveJob note), stating that it walks `pending` and `active` subscriptions and reconciles missed subscription payments (noting `SyncSubscriptionJob.perform_later(subscription)` for single/suspended subscriptions), warning against mismatched `test_`/`live_` API keys, and noting idempotent hooks on first run against unbackfilled subscriptions; cross-reference from `## Reacting to events`.
  2. In `docs/tutorial.md` (`## Part 8: Production hardening`), add `### Syncing subscriptions on a schedule` with a concrete Solid Queue `config/recurring.yml` snippet and the `test_`/`live_` API key warning, and add scheduling `MolliePay::SyncSubscriptionsJob` to `### Production deployment checklist`.
  3. In `docs/webhooks.md`, correct the Classic vs Next-Gen table and paragraph that currently claim classic webhooks deliver subscription status changes, and document `SyncSubscriptionsJob` and `SyncSubscriptionJob` under `## Active Job`.
  4. In `docs/api.md`, document `MolliePay::Subscription#sync_with_mollie`, `MolliePay::SyncSubscriptionsJob`, and `MolliePay::SyncSubscriptionJob`.
  5. In `CHANGELOG.md` (`## [Unreleased]` → `### Added`), add a concise entry describing the scheduled subscription sync; update `AGENTS.md` job/sync summary to reflect the new jobs.
- **Test scenarios:** Test expectation: none -- documentation-only unit; verified by cross-checking every documented class name, method name, queue name, and behavior against U1–U3 implementation and running `bin/rails test` and `bin/rubocop`.
- **Verification:** All documented API names, endpoints, retry/discard rules, and scope statements match U1–U3 verbatim with no contradictory statements remaining in `docs/webhooks.md`, `README.md`, or `docs/tutorial.md`.

---

## Verification Contract

| Check | Command / Evidence | Applicability |
|---|---|---|
| Full test suite | `bin/rails test` (all Minitest unit, model, job, controller, and lib tests pass with 0 failures, 0 errors, 0 skips) | All units (U1–U4) |
| Nested SDK path guard | `bin/rails test test/lib/mollie_pay/sdk_resource_paths_test.rb` (no top-level `Mollie::Subscription.get` calls) | U2, U3 |
| Code style / lint | `bin/rubocop` (`rubocop-rails-omakase`, 0 offenses) | All units (U1–U4) |
| WebMock URL pinning | New model and job tests exercise real `Mollie::Customer::Subscription.get`, `ms.payments(limit: 250)`, `page.next`, and `Mollie::Payment.get` via WebMock on exact Mollie API v2 URLs | U2, U3 |
| SQLite lock safety | Test asserts `open_transactions` stays at baseline across Mollie HTTP calls | U2 |

---

## Definition of Done

| Scope | Criterion |
|---|---|
| U1 | `Subscription#mark_canceled!` yields only on `rows == 1`, `Payment.synced_with_mollie?` passes all parity and edge-case tests, and `mollie_fixture("subscription", ...)` updates `_links` consistently. |
| U2 | `Subscription#sync_with_mollie` passes all WebMock URL, pagination, 404-scoping, convergence-skip, single-payment `StaleSyncError`, and zero-transaction tests. |
| U3 | `SyncSubscriptionsJob` and `SyncSubscriptionJob` pass all fan-out, uncached GlobalID reload, retry, discard, and end-to-end hook tests. |
| U4 | `README.md`, `docs/tutorial.md`, `docs/webhooks.md`, `docs/api.md`, `CHANGELOG.md`, and `AGENTS.md` accurately document scheduled subscription syncing with zero contradictions. |
| Global | `bin/rails test` and `bin/rubocop` pass cleanly on the final commit; no abandoned or experimental code, no stray log files (`test/dummy/log/test.log.0`), no unrequested gems, views, or service objects exist in the diff. |
