---
title: Prevent Stale Mollie Status Regressions - Plan
type: fix
date: 2026-12-02
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Prevent Stale Mollie Status Regressions - Plan

## Goal Capsule

- **Objective:** Host applications using `mollie_pay` never see a synced payment, subscription, refund, sales invoice, mandate, or chargeback revert to an earlier state or trigger duplicate transition hooks when concurrent webhook deliveries or host mutations finish out of order, while database writes remain unblocked during Mollie API requests.
- **Means:** Combine model-level allowed-transition conditional SQL updates with an explicit integer `sync_version` compare-and-swap re-fetch loop for cyclic and mutable-field models (KTD1, KTD2).
- **Authority hierarchy:** Issue #167 acceptance criteria and `AGENTS.md` non-negotiables override implementation shortcuts; Product Contract R-IDs govern behavior; Planning Contract KTD-IDs govern mechanism; Implementation Units override neither.
- **Execution profile:** Single PR, Standard depth. Implement concurrency protections and deterministic interleaving regression tests across models, webhook jobs, and `Billable` direct writers.
- **Stop conditions:** Stop if any Mollie transition rule conflicts with existing test contracts, if a database transaction or lock would span a Mollie HTTP request, or if `bin/rails test` or `bin/rubocop` cannot pass cleanly.
- **Ownership:** `ce-work` implements and verifies all units locally; downstream review and shipping complete the PR.

---

## Product Contract

### Summary

Prevent out-of-order Mollie API responses from moving local statuses backwards or firing duplicate `on_mollie_*` hooks across `Payment`, `Subscription`, `Refund`, `SalesInvoice`, `Mandate`, and `Chargeback`. Model-level conditional SQL updates reject strictly stale transitions and arbitrate hook ownership atomically in one statement, while an integer `sync_version` compare-and-swap with bounded re-fetch in webhook jobs protects cyclic transitions and same-status mutable fields without holding any database lock across Mollie HTTP calls.

### Problem Frame

Every webhook sync in `mollie_pay` fetches the full resource from Mollie over HTTP and persists it through `record_from_mollie`. When two webhook jobs for the same resource run concurrently (or a webhook overlaps with a direct `Billable` mutation), Job A can fetch an older status (`open` or `issued`), pause while Job B fetches and persists a newer status (`paid`), and then overwrite the row with the older status. Once status moves backwards, a later delivery transitions it forward again and re-enqueues `NotifyBillableJob`.

Greptile flagged this race on PR #166 (`ProcessWebhookEventJob` for `SalesInvoice`), and GitHub issue #167 tracks fixing it across `Payment`, `Subscription`, `Refund`, and `SalesInvoice`. Transition timestamps are already write-once (`Payment` timestamps and #166's preservation of `SalesInvoice#issued_at`/`paid_at`), but status and mutable fields remain unprotected because all four models rely on an in-memory `previous_status` check and unconditional `update!`. Meanwhile, PR #148 (#137) established that no database transaction or lock may span a Mollie HTTP call (on SQLite, an open write transaction blocks the entire database for up to 60 seconds), and PR #146 (#136) established that `lock!` is a silent no-op on SQLite.

### Requirements

**Status monotonicity and lifecycle safety**

- R1. A stale Mollie response saved after a newer state must never move local `status` backwards for `Payment`, `Subscription`, `Refund`, or `SalesInvoice` during webhook syncs (and for all acyclic or terminal states on direct `record_from_mollie` calls; cyclic transitions and same-status mutable fields require passing `expected_version:` for freshness arbitration).
- R2. Legitimate Mollie lifecycle transitions—including skipped intermediate statuses, reversible cycles (`Subscription` `active` ↔ `suspended`; `SalesInvoice` `issued` ↔ `pending-payment` and `paid` ↔ `payment-reversed`), and same-status mutable field updates (`Payment` refund/capture/chargeback amounts and pending-mandate refreshes; `Subscription` swapped `amount`/`interval`; `SalesInvoice` `memo`/`due_at`/`invoice_number`)—must remain supported without allowing stale responses to revert them.
- R3. No database lock or transaction may be held across any Mollie API HTTP request.

**Hook idempotency and concurrent writer coordination**

- R4. Transition hooks (`on_mollie_*`) must fire once per real transition even when concurrent jobs observe the same transition simultaneously or when a direct `Billable` mutation races with a webhook; rejected stale responses must not clobber non-status columns or trigger `Payment` follow-up HTTP calls (`Mandate.refresh_pending_from_mollie_payment`, `Chargeback.sync_for_payment`).
- R5. Concurrent `INSERT` races (`ActiveRecord::RecordNotUnique`) on `record_from_mollie` and `Billable#create_mollie_payment` must preserve newer state rather than silently discarding the losing writer's payload, while letting genuine `Subscription` partial-unique-index collisions on a different `mollie_id` raise.

**Adjacent model consistency and compatibility**

- R6. `Mandate` must treat `invalid` as strictly terminal (preventing stale `valid` or `pending` responses from reverting a revoked mandate or re-firing `on_mollie_mandate_created`), and `Chargeback.sync_for_payment` must never clear a persisted `reversed_at` or double-fire `on_mollie_chargeback_reversed`.
- R7. Existing ActiveRecord validations (`ActiveRecord::RecordInvalid` on invalid status, non-positive or >4-decimal amounts, or missing required fields), public method signatures (`record_from_mollie`, `notify_billable`), `Billable#mollie_mark_invoice_paid` inline hook delivery, and multi-adapter compatibility (SQLite3, PostgreSQL, MySQL) must be preserved.

**Verification**

- R8. Deterministic tests must cover out-of-order stale responses, simultaneous double-transition hook races, cyclic and mutable-field interleavings with re-fetch, `RecordNotUnique` INSERT collisions, `Billable` writer races, and no-transaction-across-HTTP invariants across classic models and `SalesInvoice`.

### Acceptance Examples

- AE1. Stale payment response after paid
  - **Covers:** R1, R3, R4
  - **Given:** A local `Payment` (`open`, first payment) that Job B transitions to `paid` while Job A holds an earlier `open` response.
  - **When:** Job A attempts to save its `open` response.
  - **Then:** Local status stays `paid`, `paid_at` and amounts remain untouched, no `NotifyBillableJob` is enqueued, neither `Mandate.refresh_pending_from_mollie_payment` nor `Chargeback.sync_for_payment` runs, and Job A performs zero extra Mollie HTTP requests.
- AE2. Stale sales invoice response after paid
  - **Covers:** R1, R2, R3, R4, R8
  - **Given:** A local `SalesInvoice` (`issued`) that Job B transitions to `paid` via `ProcessWebhookEventJob` while Job A holds an earlier `issued` response fetched at the prior `sync_version`.
  - **When:** Job A resumes and calls `SalesInvoice.record_from_mollie` with its pre-fetch `expected_version:`.
  - **Then:** Job A detects the `sync_version` mismatch, re-fetches the live `paid` invoice from Mollie without holding a DB lock, keeps local status `paid` and `issued_at`/`paid_at`/`invoice_number` intact, fires `:on_mollie_sales_invoice_paid` once total, and does not re-fire `:on_mollie_sales_invoice_issued`.
- AE3. Reversible cycle and swap protection on Subscription
  - **Covers:** R1, R2, R4
  - **Given:** An `active` `Subscription` whose local row advances via `suspended` (or a `pending` subscription updated by `mollie_swap_subscription`) while Job A holds an older `active` response fetched before the update.
  - **When:** Job A attempts to persist its stale snapshot.
  - **Then:** The stale snapshot is rejected on version mismatch, Job A re-fetches the latest state from Mollie without holding a DB lock during HTTP, and local status and swapped `amount`/`interval` stay current without spurious hooks.
- AE4. Same-status Payment amount and chargeback sync
  - **Covers:** R2, R4
  - **Given:** A `paid` `Payment` receiving a webhook with `status: "paid"` and updated `amount_charged_back` (both increasing `0 -> 5.00` and reversing `5.00 -> 0.00`), or a webhook omitting `amount_charged_back` (`nil`).
  - **When:** `Payment.record_from_mollie` persists the response.
  - **Then:** Explicit amounts update and trigger `Chargeback.sync_for_payment` without re-firing paid hooks, omitted `nil` amounts preserve existing DB values, and concurrent same-status amount webhooks serialize via `sync_version` re-fetch without regressing amounts.
- AE5. Host `mollie_mark_invoice_paid` racing with `sales-invoice.paid` webhook
  - **Covers:** R4, R7
  - **Given:** An `issued` `SalesInvoice` marked paid via `Billable#mollie_mark_invoice_paid` concurrently with `ProcessWebhookEventJob` handling `sales-invoice.paid`.
  - **When:** Both writers attempt the `issued -> paid` transition.
  - **Then:** Exactly one writer wins the SQL transition (`rows == 1`), `on_mollie_sales_invoice_paid` fires once total (inline if `mollie_mark_invoice_paid` won; via `NotifyBillableJob` if the webhook won), and `paid_at` is set once.
- AE6. Concurrent INSERT collision preserving newer state
  - **Covers:** R5
  - **Given:** Two concurrent calls racing to insert the same new `mollie_id` where the winning INSERT writes `open` and the losing call holds `paid`.
  - **When:** The losing INSERT rescues `ActiveRecord::RecordNotUnique`.
  - **Then:** The losing call falls into the guarded existing-row path (or re-fetches when version-tracked), upgrades the row to `paid`, and enqueues the paid hook once.

### Scope Boundaries

**Out of scope / Non-goals (considered and not built):**

- **Webhook inbox or event-ordering table (`WebhookEvent`):** Explicitly forbidden by `AGENTS.md` ("No `WebhookEvent` model — by design").
- **ActiveJob adapter-specific concurrency locks (e.g., Solid Queue `limits_concurrency`):** Adapter-specific and unable to serialize against synchronous `Billable` controller writes; would only be reconsidered if `mollie_pay` dropped multi-adapter ActiveJob support.
- **`sync_version` column on `mollie_pay_refunds`, `mollie_pay_mandates`, and `mollie_pay_chargebacks`:** All three are strict acyclic DAGs with immutable non-status columns, so Layer 1 conditional SQL alone is 100% airtight; adding `sync_version` there would add unnecessary DDL for host apps and would only change if Mollie introduced reversible transitions or mutable non-status fields on those resources.
- **Fixing pre-existing `Mandate.record_from_mollie_payment` HTTP-500-after-paid-commit retry gap:** If Mollie returns 500 during the mandate fetch after `Payment` already committed `paid`, the job retry lands on `paid -> paid` without a pending mandate row yet; kept out of #167 because it is an orthogonal partial-failure recovery path unrelated to stale status regression.
- **Unifying `Billable#mollie_mark_invoice_paid` or `mollie_swap_subscription` hooks onto `NotifyBillableJob`:** Existing tests (`test/models/mollie_pay/billable_test.rb`) assert synchronous inline hook invocation on the billable instance; moving them would be a breaking API change outside #167.
- **Pre-HTTP version CAS and re-fetch inside `Billable#mollie_swap_subscription` for concurrent host-to-host swaps:** Two simultaneous `mollie_swap_subscription` calls already race at Mollie's `PATCH` endpoint (which has no ETag/`If-Match`), and adding a post-conflict `GET` inside `Billable` is outside #167's webhook-sync scope; bumping `sync_version` and guarding `WHERE status IN ('pending', 'active')` protects swaps against racing webhooks and cancellations, and would only be revisited if host apps required engine-level swap serialization.

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Use Hybrid Layer 1 (allowed-transition conditional SQL `UPDATE`) + Layer 2 (explicit integer `sync_version` CAS with bounded re-fetch).**
  - Research disproved issue #167's initial `lock!` + `updated_at` sketch: `lock!` is a silent no-op on SQLite (documented in `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`), and `updated_at` CAS breaks under multi-host NTP clock skew, `freeze_time` in tests, SQLite TEXT formatting mismatches, and MySQL datetime precision/rounding.
  - Pure Layer 1 (status-transition SQL alone, zero migration) cannot satisfy R1/R2 on `Subscription` (`active` ↔ `suspended`) or `SalesInvoice` (`issued` ↔ `pending-payment`, `paid` ↔ `payment-reversed`) or `Payment`/`Subscription` same-status mutable field races.
  - Pure Layer 2 (`sync_version` CAS alone) leaves direct `Model.record_from_mollie(stale)` callers unprotected and forces extra HTTP re-fetches on every concurrent stale webhook.
  - Hybrid Layer 1 + Layer 2 satisfies every requirement across SQLite3, PostgreSQL, and MySQL (`mysql2` and `trilogy` both force `CLIENT_FOUND_ROWS` in Rails 8.1, so `update_all` uniformly returns matched row counts across all four adapters). Because evidence from research decisively eliminated each alternative on concrete correctness criteria, no bake-off was warranted.
- KTD2. **Use a three-state `expected_version` contract with a private `UNTRACKED` sentinel, enforcing `AND sync_version = ?` on all tracked existing-row writes while short-circuiting both strictly stale statuses and already-converged snapshots with zero extra HTTP calls.**
  - Overloading `nil` for both direct callers and "row did not exist before HTTP GET" silently breaks CAS when a webhook and another writer race on initial insert. A frozen `UNTRACKED` sentinel keeps `expected_version: UNTRACKED` as the default for direct callers (Layer 1 only, still bumps `sync_version`, never raises `StaleSyncError`), `expected_version: nil` for webhook fetches where `pick(:sync_version)` found no row, and `expected_version: Integer` when a row existed pre-fetch.
  - Enforcing `AND sync_version = ?` on both forward transitions and same-status updates prevents a stale forward transition (e.g., `Subscription` `pending -> active` carrying pre-swap `amount`) from clobbering `mollie_swap_subscription`, and bumping `sync_version = sync_version + 1` on winning same-status writes closes the ABA no-op hole (`active -> suspended -> active`).
  - When both conditional updates match 0 rows, reloading and returning immediately with zero re-fetch whenever either (a) `strictly_stale?(db_status, target_status)` holds, OR (b) the reloaded row already matches the incoming `target_status` and every synced mutable attribute (ignoring `nil` preserve-existing fields on `Payment` and `SalesInvoice`) eliminates unauthenticated webhook burst amplification (an identical-ID flood stays 1x instead of amplifying into retries) while keeping ABA protection intact because stale cyclic payloads differ in `status` or mutable fields from the reloaded row.
- KTD3. **Place shared transition and version-CAS mechanics in an adjective-named concern (`MolliePay::Syncable`) and an uncached bounded retry loop in `MolliePay::ApplicationJob#with_stale_sync_retry`, raising `MolliePay::StaleSyncError`.**
  - Respects `AGENTS.md` (no `app/services/`, adjective-style concerns, named `MolliePay::Error` subclasses).
  - `with_stale_sync_retry` executes inside `MolliePay::ApplicationRecord.uncached { ... }` so Rails 8.1 ActiveJob's QueryCache never replays stale pre-GET `pick(:sync_version)` or `find_or_initialize_by` results across retries (without opening any DB lock or transaction). It runs up to `MAX_SYNC_ATTEMPTS = 3` total attempts per job execution (1 initial fetch plus up to 2 inline re-fetches), rescuing only `MolliePay::StaleSyncError`, before re-raising.
  - Both `ProcessWebhookJob` and `ProcessWebhookEventJob` declare `retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2` **after** `retry_on StandardError` (ActiveJob matches bottom-to-top) so sustained real contention is capped at 2 job attempts (at most 6 total fetches instead of 15).
- KTD4. **Encode verified full transitive `ALLOWED_FROM` tables per model with Terminal-State Monotonicity and asymmetric `SalesInvoice` cycle hooks.**
  - Verified against official Mollie API v2 documentation: every `ALLOWED_FROM[target]` lists all transitive reachable predecessors excluding `target` itself so `rows == 1` atomically identifies the sole transition winner.
  - Strictly terminal states (`Payment`: `paid`/`failed`/`canceled`/`expired`; `Subscription`: `canceled`/`completed`; `Refund`: `refunded`/`failed`/`canceled`; `SalesInvoice`: `cancelled`/`expired`/`failed`; `Mandate`: `invalid`) have zero egress and accept all non-terminal predecessors (zero stale-regression risk while guarding rare edge transitions such as `Payment` `authorized -> failed` or `Refund` `processing -> canceled`).
  - On `SalesInvoice`, full transitive closure holds across the active/settled cycle `{issued, pending-payment, overdue, paid, payment-reversed}`: Mollie sends no `payment-reversed` webhook and can advance a reversed invoice to `overdue`, `pending-payment`, or `issued`, so `paid` is included in `ALLOWED_FROM` for `overdue`, `pending-payment`, and the non-hook branch of `issued` (alongside `overdue` and `payment-reversed` on that non-hook `issued` branch). Layer 2 `sync_version` CAS in `ProcessWebhookEventJob` rejects any stale pre-paid or pre-reversal webhook response via 1 re-fetch while never stranding a reversed unpaid invoice as `paid`. For `target == "issued"`, SQL runs `WHERE status IN ('draft', 'issuing')` first (fires `:on_mollie_sales_invoice_issued`) and falls back to `WHERE status IN ('pending-payment', 'overdue', 'paid', 'payment-reversed')` (updates status without re-firing the issued hook). `payment-reversed -> paid` fires `:on_mollie_sales_invoice_paid` because Layer 2 `sync_version` blocks stale pre-reversal `paid` responses.
- KTD5. **Add `sync_version` (`integer, default: 0, null: false`) via a single engine migration only on `mollie_pay_payments`, `mollie_pay_subscriptions`, and `mollie_pay_sales_invoices`—never name it `lock_version`.**
  - Naming the column `lock_version` activates ActiveRecord's `ActiveRecord::Locking::Optimistic`, which would leak `ActiveRecord::StaleObjectError` into host applications and `Billable` methods after a Mollie API mutation has already succeeded, and Rails 8.1's array-form `update_all(["..."])` does not increment `lock_version` anyway.
  - `mollie_pay_refunds`, `mollie_pay_mandates`, and `mollie_pay_chargebacks` need no migration because Layer 1 alone covers their acyclic lifecycles and immutable fields.
- KTD6. **Scope concurrent `INSERT` collision recovery (`RecordNotUnique` and `:mollie_id` `:taken` `RecordInvalid`) strictly to the `new_record?` path and raise `ActiveRecord::RecordNotFound` on mid-flight row deletion.**
  - Every synced model declares `validates :mollie_id, uniqueness: true`, so whenever the winning writer commits before the losing writer's `save!` runs validations, ActiveRecord raises `ActiveRecord::RecordInvalid` (`mollie_id: :taken`) before SQL `INSERT` can trigger `RecordNotUnique`. Rescue both `ActiveRecord::RecordNotUnique` and `ActiveRecord::RecordInvalid` strictly around `new_record?` `save!`, recovering on `RecordInvalid` only when `error.record.errors.attribute_names == [:mollie_id]` and `error.record.errors.of_kind?(:mollie_id, :taken)` (re-raising all other validation failures to preserve R7).
  - On `Subscription`, a legitimate `suspended -> active` `UPDATE` can violate `idx_mollie_subs_unique_active_per_customer_name` if a replacement active subscription exists for the same `(customer_id, name)`; scoping rescue to `INSERT` lets that real conflict bubble up while retrying only same-`mollie_id` INSERT collisions (`find_by(mollie_id:)` present; otherwise re-raise).
  - If `expected_version.is_a?(Integer)` and `find_or_initialize_by` yields `new_record?` (row was deleted during HTTP GET), raise `ActiveRecord::RecordNotFound` instead of `StaleSyncError` so webhook jobs never resurrect a deleted payment on attempt 2; rescue `ActiveRecord::RecordNotFound` in `ProcessWebhookJob#sync_payment` (matching `sync_subscription`, `sync_refund`, and `ProcessWebhookEventJob#sync_sales_invoice`, plus `AGENTS.md`) and preload `includes(customer: :owner)` in `sync_sales_invoice`.
- KTD7. **Validate upfront before SQL, type-cast bound values, omit `nil` preserve-existing columns from raw `SET`, and always `reload` before returning.**
  - Running `record.assign_attributes(...)` + `record.validate!` before checking `ALLOWED_FROM` preserves `ActiveRecord::RecordInvalid` parity on unknown statuses and invalid amounts.
  - Reading type-cast datetime/decimal values from `record` (via `type_for_attribute`) before binding into `update_all` prevents SQLite ISO8601 `'T'` vs `' '` string-comparison corruption in `SalesInvoice.overdue`.
  - Omitting `nil` preserve-existing columns (`Payment` `amount_*`, `subscription_id`, `SalesInvoice` `issued_at`/`paid_at`) from the SQL `SET` clause avoids PostgreSQL untyped-`NULL` `COALESCE` quirks, and never referencing another newly assigned column inside `SET` avoids MySQL left-to-right `SET` evaluation divergence.
  - Always calling `record.reload` on every existing-record return path clears dirty attributes assigned for validation even when a stale update matched 0 rows.
- KTD8. **Route direct `Billable` status/field writers through conditional updates that increment `sync_version`, preserving existing `Billable` hook contracts.**
  - `mollie_cancel_payment`, `mollie_cancel_subscription`, `mollie_swap_subscription`, `mollie_mark_invoice_paid`, and `mollie_revoke_mandate` update through model-owned conditional/version-bumping methods so racing webhooks detect the write and cannot revert status or swapped attributes.
  - `mollie_mark_invoice_paid` guards its SQL update with `WHERE id = ? AND status = 'issued'` (matching the existing `unless invoice.issued?` check in `billable.rb`) and fires `on_mollie_sales_invoice_paid(invoice)` inline on `self` only when that update matches 1 row (preventing double-hooks with `sales-invoice.paid` while preserving existing synchronous tests and never mutating a `payment-reversed` invoice).
  - `mollie_swap_subscription` guards its SQL update with `WHERE id = ? AND status IN ('pending', 'active')` while incrementing `sync_version`.
  - `create_mollie_payment` rescues `ActiveRecord::RecordInvalid` and `ActiveRecord::RecordNotUnique` when an ultra-fast webhook already inserted `mollie_id`, attaching `checkout_url` via `COALESCE` + `sync_version + 1` without touching `status`.

### Assumptions

Unvalidated defaults carried into this non-interactive plan for reviewer scrutiny:

- `MAX_SYNC_ATTEMPTS = 3` total attempts per job execution (1 initial fetch plus up to 2 inline re-fetches) paired with `retry_on MolliePay::StaleSyncError, attempts: 2` balances fast contention resolution against Mollie API rate limits.
- Host apps upgrading to the next `mollie_pay` release can run one standard engine migration (`bin/rails mollie_pay:install:migrations db:migrate`) adding `sync_version` to `mollie_pay_payments`, `mollie_pay_subscriptions`, and `mollie_pay_sales_invoices`.
- On `SalesInvoice`, `pending-payment -> issued` (failed automated mandate attempt reverting to manual payment) should not re-fire `on_mollie_sales_invoice_issued`, while `payment-reversed -> paid` (genuine re-payment after reversal) should fire `on_mollie_sales_invoice_paid`.
- Direct callers of `Model.record_from_mollie` without `expected_version:` keep their existing call signature, receive Layer 1 stale-status protection and `sync_version` increments, and never receive `StaleSyncError`.
- Fixing adjacent stale-write bugs in `Mandate` (`invalid` terminal state + `RecordNotUnique`) and `Chargeback` (`reversed_at` preservation + single-winner reversal hook) belongs in the same PR so every synced model in the engine shares one consistent concurrency standard.

### High-Level Technical Design

#### Webhook sync and conditional persistence flow

```mermaid
flowchart TB
  Job["Webhook Job (ProcessWebhookJob / ProcessWebhookEventJob)"] --> ReadVer["Read expected_version before HTTP GET (nil if no local row)"]
  ReadVer --> Fetch["HTTP GET from Mollie API (outside any DB tx/lock)"]
  Fetch --> Lookup["Model.record_from_mollie(..., expected_version:)"]
  Lookup --> IsNew{"Local row new_record?"}

  IsNew -->|yes| CheckDel{"expected_version is Integer?"}
  CheckDel -->|yes| RaiseNotFound["Raise RecordNotFound (deleted mid-flight; discard without resurrecting)"]
  CheckDel -->|no| Insert["save! (validates all attrs)"]
  Insert -->|ok| NewHooks["Enqueue initial hooks / Chargeback sync"]
  Insert -->|RecordNotUnique or mollie_id :taken| FindExist{"find_by(mollie_id:) exists?"}
  FindExist -->|no| ReRaise["Re-raise (Subscription partial index)"]
  FindExist -->|yes| Existing["Existing-row path"]

  IsNew -->|no| Existing
  Existing --> Validate["assign_attributes + validate! (upfront)"]
  Validate --> NilRace{"tracked and expected_version.nil?"}
  NilRace -->|yes| ReloadCheck["reload -> strictly_stale? or already converged?"]
  NilRace -->|no| StepB1["B1: Conditional UPDATE WHERE id AND status IN ALLOWED_FROM (+ sync_version if tracked)"]

  StepB1 -->|rows == 1| WinTrans["reload -> enqueue transition hook (+ Chargeback sync)"]
  StepB1 -->|rows == 0| StepB2["B2: Conditional UPDATE WHERE id AND status = target (+ sync_version if tracked; bumps sync_version)"]
  StepB2 -->|rows == 1| WinSame["reload -> no status hook (Payment: pending-mandate / Chargeback check)"]
  StepB2 -->|rows == 0| ReloadCheck

  ReloadCheck -->|strictly stale or converged| DoneStale["Return reloaded row (0 extra HTTP calls, 0 hooks)"]
  ReloadCheck -->|tracked conflict| RaiseStale2["Raise StaleSyncError"]
  ReloadCheck -->|untracked| DoneDirect["Return reloaded row"]

  RaiseStale2 --> Retry{"attempt < 3?"}
  Retry -->|yes| ReadVer
  Retry -->|no| AJRetry["Re-raise to ActiveJob retry_on StaleSyncError (attempts: 2)"]
```

#### Cyclic vs terminal status boundaries

```mermaid
stateDiagram-v2
  state "Payment / Refund / Mandate (Strict DAGs)" as DAG {
    [*] --> NonTerminal
    NonTerminal --> Terminal: One-way (Layer 1 blocks all regressions)
    Terminal --> [*]
  }
  state "Subscription (1 Cycle)" as Sub {
    [*] --> pending
    pending --> active
    pending --> suspended
    active --> suspended: Guarded by sync_version
    suspended --> active: Guarded by sync_version
    active --> SubTerminal: canceled / completed
    suspended --> SubTerminal
    pending --> SubTerminal
  }
  state "SalesInvoice (2 Cycles; paid non-terminal)" as SI {
    [*] --> draft
    draft --> issuing
    issuing --> issued: fires issued hook
    issued --> pending_payment: Guarded by sync_version
    pending_payment --> issued: no issued hook
    issued --> overdue
    issued --> paid: fires paid hook
    overdue --> paid: fires paid hook
    paid --> payment_reversed: Guarded by sync_version
    payment_reversed --> paid: fires paid hook
    paid --> SITerminal: cancelled / expired
    draft --> SITerminal: cancelled / expired / failed
  }
```

#### Verified `ALLOWED_FROM` transition matrix

| Model | `sync_version` | Target Status → `ALLOWED_FROM` (Transitive Predecessors) | Terminal States (Zero Egress) | Same-Status Mutable Behavior |
|---|---|---|---|---|
| `Payment` | Yes | `open`: `[]`; `pending`: `[open]`; `authorized`: `[open, pending]`; `paid`/`failed`/`canceled`/`expired`: `[open, pending, authorized]` | `paid`, `failed`, `canceled`, `expired` | Updates present `amount_*` / `subscription_id`; triggers `Mandate.refresh_pending_from_mollie_payment` (`paid` + `first`) and `Chargeback.sync_for_payment` (`amount_charged_back` delta). |
| `Subscription` | Yes | `pending`: `[]`; `active`: `[pending, suspended]`; `suspended`: `[pending, active]`; `canceled`/`completed`: `[pending, active, suspended]` | `canceled`, `completed` | Updates `amount`, `currency`, `interval`; never overwrites `name`. |
| `Refund` | No | `queued`: `[]`; `pending`: `[queued]`; `processing`: `[queued, pending]`; `refunded`/`failed`/`canceled`: `[queued, pending, processing]` | `refunded`, `failed`, `canceled` | Updates `payment_id`/`amount`/`currency` idempotently; no hook. |
| `SalesInvoice` | Yes | `draft`: `[]`; `issuing`: `[draft]`; `issued`: `[draft, issuing]` (hook) + `[pending-payment, overdue, paid, payment-reversed]` (no hook); `pending-payment`: `[draft, issuing, issued, overdue, paid, payment-reversed]`; `overdue`: `[draft, issuing, issued, pending-payment, paid, payment-reversed]`; `paid`: `[draft, issuing, issued, pending-payment, overdue, payment-reversed]`; `payment-reversed`: `[draft, issuing, issued, pending-payment, overdue, paid]`; `cancelled`/`expired`: `[draft, issuing, issued, pending-payment, overdue, paid, payment-reversed]`; `failed`: `[draft, issuing]` | `cancelled`, `expired`, `failed` | Updates `invoice_number`, `amount`, `currency`, `recipient_identifier`, `memo`, `due_at`, and write-once `issued_at`/`paid_at`; no hook. |
| `Mandate` | No | `pending`: `[]`; `valid`: `[pending]`; `invalid`: `[pending, valid]` | `invalid` | Updates `customer_id`, `method` via conditional `UPDATE`; never overwrites `invalid`. |
| `Chargeback` | No | Two-state on `reversed_at`: `INSERT` (`UNIQUE(mollie_id)`) fires `:on_mollie_chargeback_received`; `WHERE reversed_at IS NULL` setting non-nil `reversed_at` fires `:on_mollie_chargeback_reversed`. | `reversed_at IS NOT NULL` | Never clears persisted `reversed_at`; updates mutable metadata idempotently. |

### System-Wide Impact

- **Database migration & deploy order:** Host apps must run the new engine migration adding `sync_version` (`integer, default: 0, null: false`, instant metadata-only DDL on SQLite 3, PostgreSQL 11+, MySQL 8+) before deploying the updated worker code. Document this explicitly in `CHANGELOG.md`.
- **Cross-DB SQL guarantees:** Conditional `update_all` returns matched rows consistently across SQLite3 (`sqlite3_changes`), PostgreSQL (`PQcmdTuples` + `EvalPlanQual`), and MySQL2/Trilogy (`CLIENT_FOUND_ROWS` forced in Rails 8.1 + InnoDB current read). All SQL uses ANSI `COALESCE`, explicit `updated_at` bound parameters (`Time.current`), and no cross-column `SET` dependencies.
- **No transactions across HTTP:** `Payment#notify_billable` (`Mandate.record_from_mollie_payment`), `Mandate.refresh_pending_from_mollie_payment`, and `Chargeback.sync_for_payment` all run after auto-committed single-statement `update_all` calls, keeping open transaction counts unchanged across every Mollie request.

### Risks & Dependencies

- **Risk: Incomplete `ALLOWED_FROM` silently drops a legitimate Mollie status transition.** Mitigation: Every model has an explicit test asserting `STATUSES.sort == ALLOWED_FROM.keys.sort`, zero self-edges, and coverage of all verified Mollie API transitions plus Terminal-State Monotonicity.
- **Risk: `update_all` bypasses ActiveRecord validations and type casting.** Mitigation: Upfront `assign_attributes` + `validate!` before SQL, explicit extraction of type-cast values via `type_for_attribute` (especially `SalesInvoice` datetimes on SQLite), and unconditional `reload` before returning, all pinned by unit tests.
- **Risk: `Subscription` `suspended -> active` colliding with a replacement active subscription on `idx_mollie_subs_unique_active_per_customer_name`.** Mitigation: Scope `rescue ActiveRecord::RecordNotUnique` strictly to `INSERT` (`new_record?`) so genuine `UPDATE` index violations bubble up cleanly instead of looping or being swallowed.
- **Risk: Existing `sales_invoice_test.rb` `RecordNotUnique` stub breaks when rescue narrows to `INSERT`.** Mitigation: Update that test in U4 to cover both the `:mollie_id` `:taken` `RecordInvalid` path (unpersisted duplicate against existing row) and a true DB `RecordNotUnique` path (inserting the competing row inside a `before_create` hook after validation passes).
- **Risk: Automated CI and dummy tests execute only on SQLite3.** Mitigation: Restrict raw SQL in `MolliePay::Syncable` strictly to ANSI `COALESCE`, explicit `Time.current` bound parameters, `type_for_attribute` casts, omitted `nil` preserve-existing columns, and no cross-column `SET` expressions, verified against Rails 8.1's `sqlite3`, `postgresql`, `mysql2`, and `trilogy` adapter implementations.

### Sources & Research

- GitHub issue #167 and PR #166 review thread (`app/jobs/mollie_pay/process_webhook_event_job.rb`, commit `a937c32`).
- Institutional learnings: `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md` (#146, commit `624cffc`), `docs/solutions/logic-errors/hook-lost-when-webhook-job-retries-after-save.md` (#147, commit `e29464b`), `docs/solutions/integration-issues/mollie-chargeback-model-api-discovery.md`, `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`.
- Prior concurrency commits: `c511293` (#137, no DB transaction across Mollie HTTP), `bfd4497` (#106, concurrent customer creation).
- Official Mollie API v2 documentation (`docs.mollie.com`) for Payments, Subscriptions, Refunds, Sales Invoices (GA), Mandates, and webhooks; Rails 8.1.4.1 ActiveRecord adapter source (`sqlite3`, `postgresql`, `mysql2`, `trilogy`).

---

## Implementation Units

### U1. Add sync_version migration, StaleSyncError, and shared Syncable and job retry primitives

- **Goal:** Establish the schema column, error class, shared conditional-update concern, and bounded job retry helper that all synced models and webhook jobs build on.
- **Requirements:** R1, R2, R3, R7
- **Dependencies:** None
- **Files:**
  - Create: `db/migrate/20261202000001_add_sync_version_to_mollie_pay_tables.rb`
  - Modify: `test/dummy/db/schema.rb` (regenerated via `bin/rails db:migrate` / `db:test:prepare`)
  - Modify: `lib/mollie_pay/errors.rb`
  - Create: `app/models/concerns/mollie_pay/syncable.rb`
  - Modify: `app/jobs/mollie_pay/application_job.rb`
  - Create: `test/models/mollie_pay/syncable_test.rb` (unit-level seam verifying shared `strictly_stale?`, SQL assignment builder, and `with_stale_sync_retry` attempt cap; model-specific SQL and hook races are covered in U2–U5)
- **Approach:**
  1. Add migration adding `sync_version` (`:integer, default: 0, null: false`) to `mollie_pay_payments`, `mollie_pay_subscriptions`, and `mollie_pay_sales_invoices` per KTD5.
  2. Define `class StaleSyncError < Error; end` in `lib/mollie_pay/errors.rb` per KTD3.
  3. Create `MolliePay::Syncable` (`ActiveSupport::Concern`) providing the frozen `UNTRACKED` sentinel, `strictly_stale?(current_status, target_status)`, `INSERT`-scoped duplicate recovery (`RecordNotUnique` and sole-error `:mollie_id` `:taken` `RecordInvalid`), already-converged snapshot detection (returning reloaded row with zero re-fetches when status and synced mutable attributes already match), and reusable conditional `update_all` helpers implementing KTD2, KTD6, and KTD7 (supporting both version-tracked models with `sync_version` and non-versioned DAG models without `sync_version`, parameterized `SET` building with `COALESCE` for write-once timestamps and omission of `nil` preserve-existing fields, and automatic `updated_at = Time.current`).
  4. Add a private `with_stale_sync_retry(max_attempts: MAX_SYNC_ATTEMPTS)` helper (`MAX_SYNC_ATTEMPTS = 3` total attempts) on `MolliePay::ApplicationJob` per KTD3 that runs its block inside `MolliePay::ApplicationRecord.uncached { ... }`, rescues only `MolliePay::StaleSyncError`, and re-raises once attempts are exhausted.
- **Patterns to follow:** `app/models/concerns/mollie_pay/has_uuid.rb` for engine concern layout; `app/models/mollie_pay/mandate.rb` (`record_status`) for parameterized `update_all` + `COALESCE` style; `AGENTS.md` method ordering and expanded conditionals.
- **Test scenarios:**
  - Happy path: migration runs cleanly up and down, defaulting `sync_version` to `0` on `payments`, `subscriptions`, and `sales_invoices`.
  - Happy path: `with_stale_sync_retry` succeeds on attempt 1 with zero retries and succeeds on attempt 2 or 3 when earlier attempts raise `StaleSyncError`.
  - Error path: `with_stale_sync_retry` re-raises `StaleSyncError` after 3 failed attempts and does not swallow or retry unrelated exceptions (`Mollie::RequestError`, `ActiveRecord::RecordInvalid`).
  - Edge cases: `UNTRACKED` sentinel is distinct from `nil`, and `strictly_stale?` returns `false` for same-status or allowed predecessors and `true` for disallowed predecessors.
- **Verification:** Schema loads cleanly in dummy test DB, `Syncable` and `ApplicationJob` helper tests pass, and existing suite stays green.

### U2. Guard Payment and Chargeback syncs against stale responses and races

- **Goal:** Protect `Payment.record_from_mollie` and `Chargeback.sync_for_payment` with Layer 1 allowed-transition SQL, Layer 2 `sync_version` CAS on `Payment`, safe `RecordNotUnique` INSERT recovery, and stale-response side-effect suppression.
- **Requirements:** R1, R2, R3, R4, R5, R6, R7, R8
- **Dependencies:** U1
- **Files:**
  - Modify: `app/models/mollie_pay/payment.rb`
  - Modify: `app/models/mollie_pay/chargeback.rb`
  - Modify: `test/models/mollie_pay/payment_test.rb` (model seam proving `Payment` transition SQL, `sync_version` CAS, validation parity, `RecordNotUnique` recovery, and follow-up call gating; misses job-level retry orchestration covered in U5)
  - Modify: `test/models/mollie_pay/chargeback_test.rb` (model seam proving atomic `INSERT` and `WHERE reversed_at IS NULL` reversal hook gating)
- **Approach:**
  1. Include `MolliePay::Syncable` in `Payment`, define `ALLOWED_FROM` per KTD4, and update `Payment.record_from_mollie(mp, expected_version: UNTRACKED)` to execute the KTD2/KTD6/KTD7 flow while keeping `notify_billable` public signature intact.
  2. Preserve `subscription_id` linkage (`COALESCE(subscription_id, ?)` when `mp.subscription_id` resolves locally), write-once timestamps (`paid_at`, `authorized_at`, `failed_at`, `canceled_at`, `expired_at` via `COALESCE`), and omit `nil` `amount_refunded`/`amount_remaining`/`amount_captured`/`amount_charged_back` from `SET` while writing explicit decimals (including `0.00` on chargeback reversal).
  3. On rejected/stale responses, return the reloaded `payment` immediately without invoking `notify_billable`, `Mandate.refresh_pending_from_mollie_payment`, or `Chargeback.sync_for_payment`. On same-status `paid -> paid` updates that match 1 row, run `Mandate.refresh_pending_from_mollie_payment` (when `first_payment?`) and `Chargeback.sync_for_payment` (when `amount_charged_back` changed) outside any transaction.
  4. Add a model helper (e.g., `mark_canceled!`) on `Payment` for `Billable#mollie_cancel_payment` (wired in U5) using conditional `UPDATE` + `COALESCE(canceled_at, ?)` + `sync_version = sync_version + 1`.
  5. Update `Chargeback.sync_for_payment` per KTD6/KTD7: scope `RecordNotUnique` to `INSERT` (falling through once to existing-row update so a losing call carrying `reversed_at` is not dropped), validate upfront, cast `created_at_mollie`/`reversed_at`, update `WHERE id = ? AND reversed_at IS NULL` when `reversed_at` is present (enqueuing `:on_mollie_chargeback_reversed` only when `rows == 1`), and never clear `reversed_at` when incoming `reversed_at` is `nil`.
- **Execution note:** Add failing regression tests for stale status regression, duplicate concurrent transition, and `Chargeback` `reversed_at` clobbering before rewriting `record_from_mollie` and `sync_for_payment`.
- **Patterns to follow:** `test/models/mollie_pay/mandate_test.rb` stale-instance stubbing pattern (`find_or_initialize_by` returning preloaded record) and `Organization.define_method` with `ensure` removal.
- **Test scenarios:**
  - Happy path: `Payment::ALLOWED_FROM` keys match `Payment::STATUSES` with no self-edges; all valid forward transitions (`open -> pending -> authorized -> paid`, `open -> paid`, `authorized -> canceled/expired/failed`) persist, set transition timestamp once, increment `sync_version`, and enqueue the exact hook.
  - Edge case (AE1): Stale `open`, `pending`, or `authorized` landing on `paid`/`canceled`/`failed`/`expired` leaves DB untouched, returns reloaded record with no dirty attributes, enqueues no `NotifyBillableJob`, and triggers neither `Mandate.refresh_pending_from_mollie_payment` nor `Chargeback.sync_for_payment` (even when `expected_version:` mismatches—returns without raising `StaleSyncError`).
  - Edge case (AE4): Same-status `paid -> paid` updates explicit `amount_refunded`/`amount_remaining`/`amount_captured`/`amount_charged_back` (both `0 -> 5.00` and `5.00 -> 0.00` triggering `Chargeback.sync_for_payment`), preserves existing DB amounts when Mollie omits them (`nil`), refreshes pending mandates on first payments, increments `sync_version`, and enqueues no payment-paid hook.
  - Concurrency: Two writers with stale preloaded `open` instances both recording `paid` fire the paid hook once; tracked `expected_version:` mismatch on same-status `paid -> paid` with a differing mutable amount (`amount_refunded`) raises `StaleSyncError`, while an identical-snapshot `paid -> paid` mismatch returns the reloaded row without raising `StaleSyncError`; `expected_version: nil` finding an existing non-stale row with differing attributes raises `StaleSyncError`; `expected_version: Integer` finding `new_record?` raises `ActiveRecord::RecordNotFound`.
  - Error path (AE6): Concurrent `INSERT` collision (both `:mollie_id` `:taken` `RecordInvalid` and real DB `RecordNotUnique` via `before_create`) where winner wrote `open` and loser has `paid` upgrades to `paid` and fires hook once (direct caller) or raises `StaleSyncError` (tracked `nil`); invalid status (`"nonsense"`), zero amount, and 5-decimal amount raise `ActiveRecord::RecordInvalid` on existing rows.
  - `Chargeback`: Stale sync with `reversed_at: nil` keeps persisted `reversed_at` intact and enqueues no reversal hook; concurrent duplicate reversal enqueues `:on_mollie_chargeback_reversed` once; concurrent INSERT `RecordNotUnique` where loser carries `reversed_at` still records reversal and fires `:on_mollie_chargeback_reversed`.
- **Verification:** Payment and Chargeback test suites pass completely with all new transition, race, and validation tests green.

### U3. Guard Subscription, Refund, and Mandate syncs against stale responses and races

- **Goal:** Apply Layer 1 allowed-transition SQL to `Subscription`, `Refund`, and `Mandate` (fixing `Mandate`'s `invalid` terminal bug and missing `RecordNotUnique` handling) plus Layer 2 `sync_version` CAS on `Subscription`.
- **Requirements:** R1, R2, R3, R4, R5, R6, R7, R8
- **Dependencies:** U1
- **Files:**
  - Modify: `app/models/mollie_pay/subscription.rb`
  - Modify: `app/models/mollie_pay/refund.rb`
  - Modify: `app/models/mollie_pay/mandate.rb`
  - Modify: `test/models/mollie_pay/subscription_test.rb` (model seam covering `active <-> suspended` cycle CAS, terminal `canceled`/`completed`, partial unique index safety, and `name` preservation)
  - Modify: `test/models/mollie_pay/refund_test.rb` (model seam covering strict DAG transitions, double-hook prevention, and `RecordNotUnique` recovery)
  - Modify: `test/models/mollie_pay/mandate_test.rb` (model seam verifying `invalid` is strictly terminal and `RecordNotUnique` INSERT recovery)
- **Approach:**
  1. Include `MolliePay::Syncable` in `Subscription` with `ALLOWED_FROM` per KTD4 and `record_from_mollie(ms, expected_version: UNTRACKED)`. Preserve setting `name` only on `new_record?`. Enforce `AND sync_version = ?` on all tracked updates (including `pending -> active` and same-status no-ops per KTD2). Scope `RecordNotUnique` strictly to `INSERT` and re-raise when `find_by(mollie_id:)` is `nil` per KTD6. Add model helpers for `Billable#mollie_cancel_subscription` (conditional cancel + `sync_version + 1`) and `Billable#mollie_swap_subscription` (validated `amount`/`interval` update + `sync_version + 1`).
  2. Include `MolliePay::Syncable` in `Refund` with `ALLOWED_FROM` per KTD4 (no `sync_version` per KTD5). Scope `RecordNotUnique` to `INSERT`, validate upfront, use `COALESCE(refunded_at, ?)`, and enqueue `:on_mollie_refund_processed` only when `rows == 1` into `"refunded"` (or on new-record insert as `"refunded"`).
  3. Include `MolliePay::Syncable` in `Mandate` (`ALLOWED_FROM` per KTD4, no `sync_version` per KTD5): route existing-row updates through `Syncable` Step B1 (`ALLOWED_FROM` transitions for `pending -> valid` and `pending`/`valid -> invalid`) and Step B2 (same-status `status = target` updates for `customer_id`/`method` without firing hooks), keeping `"invalid"` strictly terminal with upfront validation and `INSERT`-scoped duplicate recovery (`RecordNotUnique` and `:mollie_id` `:taken` `RecordInvalid`), and add a helper for `Billable#mollie_revoke_mandate`.
- **Execution note:** Write failing tests for `Mandate` `invalid -> valid` regression, `Subscription` `canceled -> active` / stale `active` over `suspended`, and `Refund` `refunded -> processing` before updating the models.
- **Patterns to follow:** `app/models/mollie_pay/mandate.rb` and `test/models/mollie_pay/mandate_test.rb`.
- **Test scenarios:**
  - `Subscription` happy path: `ALLOWED_FROM` keys match `STATUSES`; `pending -> active -> suspended -> active -> canceled/completed` all work; `name` preserved on updates and read from metadata on insert.
  - `Subscription` edge/concurrency (AE3): Stale `pending`/`active`/`suspended` landing on `canceled`/`completed` leaves status/attributes untouched with zero hooks and zero `StaleSyncError`; tracked `expected_version:` mismatch on `suspended` vs stale `active` or `pending` after `mollie_swap_subscription` raises `StaleSyncError`; same-status `active -> active` increments `sync_version` (ABA no-op bump); concurrent double-cancel fires `:on_mollie_subscription_canceled` once.
  - `Subscription` error path (AE6): Concurrent `INSERT` collision on same `mollie_id` recovers and upgrades status; `INSERT` collision on `(customer_id, name)` for a *different* `mollie_id` re-raises `RecordNotUnique`; legitimate `suspended -> active` `UPDATE` colliding with a replacement active subscription bubbles up `RecordNotUnique`; invalid status/amount raises `RecordInvalid`.
  - `Refund`: `ALLOWED_FROM` keys match `STATUSES`; stale `queued`/`pending`/`processing` landing on `refunded`/`failed`/`canceled` leaves DB untouched and fires no hook; concurrent double `processing -> refunded` fires `:on_mollie_refund_processed` once; concurrent `INSERT` collision upgrades `pending -> refunded`; invalid status/amount raises `RecordInvalid`.
  - `Mandate`: `ALLOWED_FROM` keys match `STATUSES`; stale `valid` or `pending` landing on `invalid` keeps status `invalid`, preserves `method`, and enqueues no `:on_mollie_mandate_created`; concurrent `INSERT` `RecordNotUnique` recovers cleanly (`pending` winner + `valid` loser fires `:on_mollie_mandate_created` once).
- **Verification:** Subscription, Refund, and Mandate test suites pass with zero failures or regressions.

### U4. Guard SalesInvoice syncs with cyclic-status and hook-safety rules

- **Goal:** Protect `SalesInvoice.record_from_mollie` across all 10 Mollie statuses with Layer 1 allowed-transition SQL, asymmetric cycle hook handling, Layer 2 `sync_version` CAS, and safe datetime casting.
- **Requirements:** R1, R2, R3, R4, R5, R7, R8
- **Dependencies:** U1
- **Files:**
  - Modify: `app/models/mollie_pay/sales_invoice.rb`
  - Modify: `test/models/mollie_pay/sales_invoice_test.rb` (model seam verifying all 10 statuses, asymmetric cycle hooks, `sync_version` CAS, `due_at` casting for `overdue` scope, and real INSERT `RecordNotUnique` recovery)
- **Approach:**
  1. Include `MolliePay::Syncable` in `SalesInvoice`, define `ALLOWED_FROM` and `ISSUED_HOOK_FROM = %w[ draft issuing ].freeze` per KTD4, and update `SalesInvoice.record_from_mollie(mollie_si, customer, expected_version: UNTRACKED)`.
  2. Implement asymmetric `issued` hook handling per KTD4: when transitioning to `"issued"` on an existing row, run `WHERE status IN ('draft', 'issuing')` first (enqueues `:on_mollie_sales_invoice_issued` if `rows == 1`), else run `WHERE status IN ('pending-payment', 'overdue', 'paid', 'payment-reversed')` (updates status and mutable fields without firing the issued hook). For `target == "paid"`, run `WHERE status IN (ALLOWED_FROM["paid"])` (enqueues `:on_mollie_sales_invoice_paid` on `rows == 1`, including `payment-reversed -> paid`).
  3. Preserve `issued_at` and `paid_at` once set via `COALESCE` (omitting `nil` incoming values from `SET`), cast `issued_at`/`paid_at`/`due_at` via `type_for_attribute` before `update_all` per KTD7, and handle `new_record?` initial hooks (`issued` -> issued hook; `paid` -> paid hook).
  4. Add a model helper (e.g., `mark_paid!`) returning whether this call won the `WHERE id = ? AND status = 'issued'` SQL transition (updating `status`, `COALESCE(paid_at, ?)`, `sync_version = sync_version + 1`) for `Billable#mollie_mark_invoice_paid` in U5.
  5. Update the existing `RecordNotUnique` test in `test/models/mollie_pay/sales_invoice_test.rb` per KTD6 to test both the `:mollie_id` `:taken` `RecordInvalid` path (unpersisted duplicate against existing row) and a real DB `RecordNotUnique` path (inserting the competing row in a `before_create` callback after validation passes), and strengthen the existing stale-`issued`-after-`paid` test to verify `expected_version:` raises `StaleSyncError` without changing status or enqueuing hooks while preserving `issued_at` and `paid_at`.
- **Patterns to follow:** `app/models/mollie_pay/sales_invoice.rb` existing `STATUS_*` constants and `test/models/mollie_pay/sales_invoice_test.rb` `MOLLIE_STATUSES` verification.
- **Test scenarios:**
  - Happy path: `ALLOWED_FROM` keys match `STATUSES` (all 10) with no self-edges; `draft -> issuing -> issued -> paid -> payment-reversed -> paid`, skipped post-reversal transitions (`paid -> overdue`, `paid -> pending-payment`, `paid -> issued`), and terminal transitions (`cancelled`, `expired`, `failed`) all succeed and fire expected hooks.
  - Edge case (AE2): Tracked `expected_version:` mismatch when stale `issued`/`pending-payment`/`overdue` lands on `paid` leaves status `paid`, preserves `issued_at`/`paid_at`/`invoice_number`, enqueues zero hooks, and raises `StaleSyncError` so the job re-fetches; stale `draft`/`issuing` landing on `paid`, or any status landing on terminal `cancelled`/`expired`/`failed`, returns reloaded record with zero `StaleSyncError` and zero hooks even on untracked direct calls.
  - Edge case (asymmetric cycle hooks): `pending-payment -> issued` (and `paid -> issued`) updates status to `issued` without re-firing `:on_mollie_sales_invoice_issued`; `payment-reversed -> paid` transitions to `paid` and fires `:on_mollie_sales_invoice_paid`; stale `paid` with older `expected_version:` landing on `payment-reversed` raises `StaleSyncError` and leaves status `payment-reversed` with zero hooks.
  - Edge case (SQLite datetime casting): Recording an `issued` invoice with an ISO8601 string `due_at` in the past still appears in `SalesInvoice.overdue`.
  - Concurrency (AE6): Concurrent double `issued -> paid` fires `:on_mollie_sales_invoice_paid` once; both `:mollie_id` `:taken` `RecordInvalid` and real DB `INSERT` `RecordNotUnique` where winner inserted `draft` and loser has `paid` upgrade to `paid` and fire paid hook once; `expected_version: Integer` on deleted row raises `ActiveRecord::RecordNotFound`.
  - Error path: Unknown status (`"canceled"` single-L or `"nonsense"`) and invalid amount (`0` or 5 decimals) raise `ActiveRecord::RecordInvalid` on existing rows.
- **Verification:** `SalesInvoiceTest` passes completely with all 10 statuses, cycle rules, casting, and race tests green.

### U5. Wire optimistic version tracking and bounded re-fetch into webhook jobs and Billable direct writers

- **Goal:** Connect `ProcessWebhookJob`, `ProcessWebhookEventJob`, and `Billable` direct writers to `expected_version`, `with_stale_sync_retry`, and model conditional updates, and prove end-to-end interleaving behavior without holding DB locks across HTTP.
- **Requirements:** R1, R2, R3, R4, R5, R6, R7, R8
- **Dependencies:** U2, U3, U4
- **Files:**
  - Modify: `app/jobs/mollie_pay/process_webhook_job.rb`
  - Modify: `app/jobs/mollie_pay/process_webhook_event_job.rb`
  - Modify: `app/models/mollie_pay/billable.rb`
  - Modify: `test/jobs/mollie_pay/process_webhook_job_test.rb` (job integration seam proving pre-fetch version capture, zero re-fetches on strictly stale responses, bounded re-fetch on cycle/field conflict, ActiveJob backoff on exhaustion, and no DB transaction across Mollie HTTP)
  - Modify: `test/jobs/mollie_pay/process_webhook_event_job_test.rb` (job integration seam proving `SalesInvoice` interleavings, mid-flight deletion discard, and no DB transaction across Mollie HTTP)
  - Modify: `test/models/mollie_pay/billable_test.rb` (Billable seam proving `create_mollie_payment`, `mollie_mark_invoice_paid`, `mollie_swap_subscription`, `mollie_cancel_*`, and `mollie_revoke_mandate` races)
- **Approach:**
  1. In `ProcessWebhookJob`:
     - Add `retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2` after `retry_on StandardError` per KTD3.
     - Extract `sync_payment(mollie_id)` using `with_stale_sync_retry`: capture `expected_version = Payment.where(mollie_id: mollie_id).pick(:sync_version)` before `Mollie::Payment.get(mollie_id)`, pass `expected_version:` to `Payment.record_from_mollie`, and rescue `ActiveRecord::RecordNotFound` to log and discard cleanly per KTD6.
     - Wrap `sync_subscription(mollie_id)` in `with_stale_sync_retry`, loading `Subscription.includes(:customer).find_by!(mollie_id: mollie_id)`, reading `subscription.sync_version` before `Mollie::Customer::Subscription.get`, and passing `expected_version:`.
     - Keep `sync_refund(mollie_id)` calling `Refund.record_from_mollie` (Layer 1 only per KTD5).
  2. In `ProcessWebhookEventJob`: add `retry_on MolliePay::StaleSyncError, wait: :polynomially_longer, attempts: 2` after `retry_on StandardError` per KTD3; wrap `sync_sales_invoice(mollie_id)` in `with_stale_sync_retry`, load `SalesInvoice.includes(customer: :owner).find_by(mollie_id: mollie_id)` (fixing the N+1 on `owner`), read `invoice.sync_version` before `MolliePay.sales_invoice(mollie_id)`, pass `expected_version:`, and rescue `ActiveRecord::RecordNotFound` to log and discard cleanly per KTD6.
  3. In `Billable` per KTD8:
     - `create_mollie_payment`: rescue `ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique` on `payment.update!`, check `existing = Payment.find_by(mollie_id: mp.id)`, attach `checkout_url` via `COALESCE` + `sync_version = sync_version + 1`, and return `existing.reload` (re-raise if not found).
     - `mollie_cancel_payment`, `mollie_cancel_subscription`, `mollie_swap_subscription`, `mollie_revoke_mandate`: route writes through their model conditional/version-bumping helpers from U2/U3.
     - `mollie_mark_invoice_paid`: call `invoice.mark_paid!` and invoke `on_mollie_sales_invoice_paid(invoice)` inline on `self` only if `mark_paid!` returned `true`.
- **Patterns to follow:** `test/models/mollie_pay/billable_test.rb` `connection.open_transactions` assertion for no-transaction-across-HTTP proof; `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md` WebMock URL pinning for nested SDK re-fetches; block-form `perform_enqueued_jobs { ... }`.
- **Test scenarios:**
  - Integration (AE1, R3): `ProcessWebhookJob` interleaving on `Payment` — Job A fetches `open` while Job B saves `paid`; Job A makes **1 GET** (0 re-fetches), leaves status `paid`, fires paid hook once, and holds `open_transactions == outer` during `Mollie::Payment.get`.
  - Integration (AE4): `ProcessWebhookJob` `Payment` concurrent `paid` amount updates (`amount_refunded: 0` vs `10.00`, both orders) and `expected_version: nil` vs concurrent insert trigger re-fetch and converge on `10.00` without regressing.
  - Integration (AE3): `ProcessWebhookJob` `Subscription` interleavings — stale `active` over `suspended`, `pending` swapped mid-GET by `mollie_swap_subscription`, and ABA `active -> suspended -> active` all re-fetch via nested `/v2/customers/:id/subscriptions/:id` WebMock URL and converge cleanly with hooks firing once.
  - Integration (AE2, R3): `ProcessWebhookEventJob` `SalesInvoice` interleavings — stale `issued` fetched before `paid` triggers 1 re-fetch, keeps `paid` with hook firing once and zero re-fired issued hooks; stale `draft` over `paid` makes **1 GET** (0 re-fetches); stale `paid` over `payment-reversed` re-fetches and keeps `payment-reversed` with no duplicate paid hook; `open_transactions == outer` during `Mollie::SalesInvoice.get`.
  - QueryCache & burst safety: running `ProcessWebhookJob` and `ProcessWebhookEventJob` interleavings inside `ActiveRecord::Base.cache { ... }` still reads fresh `sync_version` on retry; concurrent identical `paid` webhook deliveries on an already-`paid` payment short-circuit at `ReloadCheck` with 0 re-fetches.
  - Error paths: 3 consecutive `StaleSyncError`s re-enqueue the webhook job via ActiveJob `retry_on MolliePay::StaleSyncError` (capped at 2 attempts); mid-flight deletion of `Payment`, `SalesInvoice`, or `Subscription` during HTTP GET discards cleanly without resurrecting the row.
  - `Billable` writer races (AE5, AE6): `create_mollie_payment` colliding with an ultra-fast `paid` webhook preserves `status: "paid"` and populates `checkout_url`; `mollie_mark_invoice_paid` losing the race to `sales-invoice.paid` webhook does not double-fire `on_mollie_sales_invoice_paid` and preserves webhook's `paid_at`; `mollie_revoke_mandate` followed by stale `valid` mandate sync keeps status `invalid`.
- **Verification:** Full `ProcessWebhookJobTest`, `ProcessWebhookEventJobTest`, and `BillableTest` pass, plus full `bin/rails test` passes.

### U6. Update documentation, institutional learnings, and changelog

- **Goal:** Document the updated sync concurrency guarantee, migration requirement, and refreshed institutional learning so future contributors and host apps have accurate guidance.
- **Requirements:** R7
- **Dependencies:** U5
- **Files:**
  - Modify: `CHANGELOG.md`
  - Modify: `AGENTS.md`
  - Modify: `docs/webhooks.md`
  - Modify: `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`
- **Approach:**
  1. Add an entry under `## [Unreleased]` → `### Fixed` in `CHANGELOG.md` describing stale-response protection across payments, subscriptions, refunds, sales invoices, mandates, and chargebacks, plus the required `bin/rails mollie_pay:install:migrations db:migrate` upgrade step for the `sync_version` column.
  2. Update `AGENTS.md` ("How the webhook flow works" and "`record_from_mollie` pattern") to reflect `MolliePay::Syncable`, conditional SQL transitions, `sync_version` CAS with bounded re-fetch, and `INSERT`-scoped `RecordNotUnique` recovery.
  3. Update `docs/webhooks.md` ("Idempotency") to explain out-of-order delivery protection without locking across Mollie API calls.
  4. Update `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md` to note that `Payment`, `Subscription`, `Refund`, `SalesInvoice`, `Mandate`, and `Chargeback` now all use conditional SQL transitions (plus `sync_version` CAS on cyclic/mutable models).
- **Test scenarios:** Test expectation: none -- documentation-only unit; verified by link/accuracy check and full suite + RuboCop pass.
- **Verification:** All documented method names, error classes, and migration instructions match the implemented code exactly.

---

## Verification Contract

| Gate | Command | Scope / Pass Condition |
|---|---|---|
| Schema & migrations | `bin/rails db:test:prepare` | New `sync_version` migration applies cleanly and `test/dummy/db/schema.rb` is in sync |
| Targeted model & job suites | `bin/rails test test/models/mollie_pay/syncable_test.rb test/models/mollie_pay/payment_test.rb test/models/mollie_pay/chargeback_test.rb test/models/mollie_pay/subscription_test.rb test/models/mollie_pay/refund_test.rb test/models/mollie_pay/mandate_test.rb test/models/mollie_pay/sales_invoice_test.rb test/models/mollie_pay/billable_test.rb test/jobs/mollie_pay/process_webhook_job_test.rb test/jobs/mollie_pay/process_webhook_event_job_test.rb` | All concurrency, stale-response, cycle, validation, and `Billable` race tests pass with 0 failures, 0 errors, 0 skips |
| Full test suite | `bin/rails test` | All existing 380+ tests and all new tests pass (including `sdk_resource_paths_test.rb`) |
| Style & lint | `bin/rubocop` | Zero offenses across all inspected files (`rubocop-rails-omakase`) |

---

## Definition of Done

- All six implementation units (U1–U6) are implemented cleanly in dependency order and committed on a feature branch.
- Every acceptance criterion from GitHub issue #167 (and R1–R8 / AE1–AE6) is backed by passing automated tests, including deterministic interleavings for classic models (`Payment`, `Subscription`, `Refund`) and `SalesInvoice`.
- Zero database locks or open transactions span any Mollie API call (verified by `open_transactions` assertions).
- `bin/rails db:test:prepare && bin/rails test` passes with 0 failures, 0 errors, and 0 skips.
- `bin/rubocop` reports 0 offenses.
- No abandoned-attempt code, stray debug statements, or unrequested abstractions remain in the diff.
