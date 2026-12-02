---
title: "A hook fires twice when two writers see the same status transition"
date: 2026-11-25
last_updated: 2026-12-02
category: logic-errors
module: MolliePay Syncable, Payment, Subscription, Refund, SalesInvoice, Mandate, Chargeback, Billable, ProcessWebhookJob, ProcessWebhookEventJob
problem_type: logic_error
component: payments
symptoms:
  - "on_mollie_mandate_created or on_mollie_subscription_swapped called when another writer already transitioned the record"
  - "A stale out-of-order Mollie response overwrote a newer stored status or mutable field"
  - "Concurrent webhook INSERTs failed with ActiveRecord::RecordInvalid (mollie_id already taken) before reaching RecordNotUnique"
  - "Inline sync retries replayed stale sync_version values from ActiveRecord QueryCache"
root_cause: concurrency
resolution_type: code_fix
severity: high
tags:
  - hooks
  - idempotency
  - concurrency
  - conditional-update
  - optimistic-locking
  - query-cache
  - sqlite
  - webhooks
---

# A hook fires twice when two writers see the same status transition

## Problem

The engine previously decided whether to fire an `on_mollie_*` hook by comparing a status loaded into memory with the status about to be written, then saving with an unconditional `update!`. Under concurrent webhook deliveries, `RefreshPendingMandateJob`, or direct `Billable` writes, two failure modes follow:

1. **Duplicate hooks:** Two writers both load the earlier status, both write the newer status, and both enqueue or invoke the transition hook.
2. **Stale status and attribute regression:** A slower worker holding an older Mollie response writes after a newer response already committed, reverting `status` (or mutable fields such as `Payment` amounts or swapped `Subscription` pricing) and letting a later delivery fire the transition hook again.

## Symptoms

- `on_mollie_mandate_created` called twice for one mandate when `RefreshPendingMandateJob` raced with a payment webhook (issue #136).
- A stale Mollie response overwriting a stored newer status across `Payment`, `Subscription`, `Refund`, `SalesInvoice`, or `Mandate` (issue #167).
- `Billable#mollie_swap_subscription` invoking `on_mollie_subscription_swapped` even when a concurrent cancel, suspend, or completion caused the conditional local update to match zero rows.
- Concurrent `record_from_mollie` inserts raising `ActiveRecord::RecordInvalid` (`mollie_id` `:taken`) instead of `ActiveRecord::RecordNotUnique` whenever the winning insert committed before the losing writer's ActiveRecord validations ran.

## What Didn't Work

- **In-memory `previous_status` comparison:** Unsafe whenever more than one job or `Billable` writer can update a row.
- **`lock!` / database transactions spanning Mollie HTTP requests:** `lock!` is a silent no-op on SQLite, and holding an open write transaction across an HTTP call to Mollie blocks all other SQLite writers for the duration of the request (issue #137).
- **Optimistic CAS on `updated_at`:** Unreliable across multi-host NTP clock skew, `freeze_time` in tests, SQLite ISO8601 text formatting, and MySQL datetime rounding.
- **Naming the version column `lock_version`:** Activates `ActiveRecord::Locking::Optimistic`, which leaks `ActiveRecord::StaleObjectError` into host apps and `Billable` calls after a Mollie API mutation has already succeeded, while array-form `update_all` does not increment `lock_version` anyway.
- **Rescuing only `ActiveRecord::RecordNotUnique` on concurrent inserts:** Every synced model declares `validates :mollie_id, uniqueness: true`, so the losing writer usually fails Rails validation with `ActiveRecord::RecordInvalid` before SQL `INSERT` runs.
- **Retrying inline inside ActiveJob without bypassing QueryCache:** Rails ActiveJob wraps job execution in ActiveRecord's query cache, so re-reading `pick(:sync_version)` on an inline retry replays the stale pre-conflict value unless wrapped in `MolliePay::ApplicationRecord.uncached`.
- **Ignoring the matched-row result of conditional `Billable` mutators:** Calling `on_mollie_subscription_swapped` unconditionally after `Subscription#record_swap!` still fires the hook when `conditional_sync_update!` matched zero rows because the subscription left `ACTIVE_STATUSES` mid-request.
- **Selecting hooks from post-reload `record.status` after a winning transition:** If a concurrent writer commits a subsequent transition (for example `active -> suspended` followed by `suspended -> canceled`) in the window between `update_all` and `record.reload`, dispatching hooks from `record.status` fires the later hook twice and drops the won transition's hook.

## Solution

Combine database-arbitrated conditional SQL updates with an explicit integer `sync_version` compare-and-swap and uncached bounded re-fetch for models that have reversible cycles or mutable non-status columns:

1. **Layer 1 — Allowed-transition conditional SQL (`MolliePay::Syncable`):**
   `Payment`, `Subscription`, `Refund`, `SalesInvoice`, and `Mandate` include `MolliePay::Syncable`, declare transitive `ALLOWED_FROM` predecessor tables, and route `record_from_mollie` through `Syncable.sync_from_mollie`. Existing-row updates validate upfront (`assign_attributes` + `validate!`), cast bound values via `type_for_attribute`, omit `nil` preserve-existing columns from raw `SET`, preserve write-once timestamps with `COALESCE`, rely on `update_all(...) == 1` to elect the single transition winner, and select hooks from the won `target_status` rather than post-reload `record.status`. `Mandate#record_status` delegates through `Syncable#sync_record_update`, and `Chargeback.update_existing_chargeback` guards reversal via `where(id: chargeback.id, reversed_at: nil).update_all(...) == 1` without clearing persisted `reversed_at`.

2. **Layer 2 — Explicit `sync_version` CAS with uncached re-fetch:**
   `db/migrate/20261202000001_add_sync_version_to_mollie_pay_tables.rb` adds `sync_version` (`integer, default: 0, null: false`) to `mollie_pay_payments`, `mollie_pay_subscriptions`, and `mollie_pay_sales_invoices`. `ProcessWebhookJob` and `ProcessWebhookEventJob` read `sync_version` before calling Mollie, pass `expected_version:`, and wrap syncs in `MolliePay::ApplicationJob#with_stale_sync_retry` (`MAX_SYNC_ATTEMPTS = 3` inside `MolliePay::ApplicationRecord.uncached`), with `retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2` declared after `retry_on StandardError`. Strictly stale transitions and already-converged snapshots short-circuit without extra HTTP fetches.

3. **INSERT-scoped duplicate recovery (`MolliePay::ApplicationRecord.save_new_mollie_record`):**
   Rescues both `ActiveRecord::RecordNotUnique` and sole-error `:mollie_id` `:taken` `ActiveRecord::RecordInvalid` strictly around `new_record?` `save!`, falling through once into the existing-row sync path while letting `Subscription` partial-unique-index violations on a different `mollie_id` raise.

4. **Conditional `Billable` direct mutators with gated inline hooks:**
   `Payment#mark_canceled!`, `Payment#attach_checkout_url!`, `Subscription#mark_canceled!`, `Subscription#record_swap!`, `Mandate#mark_invalid!`, and `SalesInvoice#mark_paid!` all go through `Syncable#conditional_sync_update!` (bumping `sync_version` on versioned tables) and return `self`. Both inline `Billable` hooks are gated on matching one row via block yield:

   ```ruby
   # app/models/mollie_pay/billable.rb
   subscription.record_swap!(
     amount:   amount || subscription.amount,
     interval: interval || subscription.interval
   ) do
     on_mollie_subscription_swapped(
       subscription,
       previous_amount: previous_amount,
       previous_interval: previous_interval
     )
   end
   ```

   (`Billable#mollie_mark_invoice_paid` similarly passes a block to `invoice.mark_paid!` to invoke `on_mollie_sales_invoice_paid(invoice)` only when the conditional update matched.)

## Why This Works

Conditional `update_all` pushes both monotonicity (`status IN (...)`) and optimistic version checks (`sync_version = ?`) into a single auto-committed statement without holding any database lock or transaction during Mollie API requests (exercised against SQLite3 in CI while keeping ANSI `COALESCE` and parameterized bindings compatible with PostgreSQL and MySQL). Wrapping the pre-fetch read and conditional write in `MolliePay::ApplicationRecord.uncached` guarantees each inline retry observes the winning writer's incremented `sync_version`, while rescuing sole-error `:mollie_id` `:taken` `RecordInvalid` alongside `RecordNotUnique` catches both pre-INSERT validation races and post-validation DB unique-constraint races without masking unrelated validation failures.

## Prevention

- Before adding a synced model, webhook job, or `Billable` mutator whose state drives a hook, arbitrate transitions in SQL (`MolliePay::Syncable` + `ALLOWED_FROM`, or `WHERE <timestamp> IS NULL` for two-state models like `Chargeback`) rather than comparing in-memory status.
- For any synced model with reversible cycles or mutable non-status columns, add an explicit `sync_version` integer column (never `lock_version` and never `updated_at` CAS) and wrap webhook re-fetches in `ApplicationJob#with_stale_sync_retry` (`ApplicationRecord.uncached`).
- Never reach for `lock!` or open a DB transaction around a Mollie HTTP call; `lock!` is a no-op on SQLite and open transactions stall all SQLite writers.
- Whenever a `Billable` method performs a conditional local update via `conditional_sync_update!` and invokes an inline host hook, return `self`, yield `self` only when `conditional_sync_update!` matched one row, and add a race test that mutates the row inside the Mollie API stub.
- Select webhook transition hooks from the `target_status` that won `update_all`, never from post-reload `record.status`.
- On concurrent-insert paths for models with `validates :mollie_id, uniqueness: true`, use `ApplicationRecord.save_new_mollie_record` so both `RecordInvalid` (`:mollie_id` `:taken`) and `RecordNotUnique` recover into the existing-row sync path.

## Related Issues

- GitHub issue #136 — pending mandate refresh race that introduced the first conditional `UPDATE`
- GitHub issue #137 — no database transactions or locks across Mollie API calls
- GitHub issue #141 — isolate webhook hooks into `NotifyBillableJob`
- GitHub issue #167 — stale Mollie response protection across `Payment`, `Subscription`, `Refund`, `SalesInvoice`, `Mandate`, and `Chargeback` (changes on this branch, unmerged as of this writing)
