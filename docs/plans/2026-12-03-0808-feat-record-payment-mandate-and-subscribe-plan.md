---
title: Record Payment Mandate and Subscribe on Mandate - Plan
type: feat
date: 2026-12-03
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Record Payment Mandate and Subscribe on Mandate - Plan

## Goal Capsule

- **Objective:** Host apps can inspect which mandate a synced Mollie payment created or used and start a subscription pinned to a specific valid mandate when a customer has multiple valid mandates.
- **Means:** Add a nullable `mandate` association on `MolliePay::Payment` populated from Mollie's `mandateId` across pre-existing and newly fetched mandates (`KTD1`, `KTD2`), and add an optional `mandate:` keyword on `Billable#mollie_subscribe` validated against customer ownership and database `"valid"` status before sending `"mandateId"` (`KTD3`, `KTD4`).
- **Authority:** Product Contract (`R1`-`R7`) governs behavior; Planning Contract (`KTD1`-`KTD6`) governs implementation mechanisms within those constraints; `AGENTS.md` governs engine-wide rules (headless engine, UUIDv7 string PKs/FKs, no service objects, no DB lock across HTTP calls, Minitest + fixtures + WebMock, RuboCop Omakase).
- **Execution profile:** Single PR on a feature branch from `master`, squash-merged by the maintainer after CI passes.
- **Stop conditions:** Any conflict with `MolliePay::Syncable` concurrency guarantees, `NotifyBillableJob` GlobalID serialization, or Mollie's `Create subscription` `mandateId` wire format.

---

## Product Contract

### Summary

Add an optional `mandate` association to `MolliePay::Payment`, link payments to their customer's `MolliePay::Mandate` during `Payment.record_from_mollie` (both for newly fetched first-payment mandates and for already-stored mandates), and extend `Billable#mollie_subscribe` with an optional `mandate:` keyword argument forwarded to Mollie as `mandateId`.

### Problem Frame

When a customer re-authorizes a recurring payment method after an earlier account bounced, the customer ends up with two valid mandates at Mollie. Today `Payment.record_from_mollie` discards Mollie's `mandate_id` on the local `MolliePay::Payment`, and `Billable#mollie_subscribe` sends no `mandateId`, letting Mollie pick any valid mandate on the customer. Hosts that need to subscribe on the newly authorized mandate must re-fetch the payment from Mollie to discover its `mandate_id` and revoke every older mandate first.

### Key Decisions

- **Omit the optional second SDK-object argument on payment hooks.** PR #147 moved webhook-triggered `on_mollie_*` hooks into `MolliePay::NotifyBillableJob` (ActiveJob + GlobalID), so `Mollie::Payment` is not serializable across job queues and persisting `payment.mandate` directly solves the mandate-discovery problem; hosts needing unpersisted SDK fields such as `metadata` call `payment.mollie_record`. Governs `R2`, `R7`.
- **Require a `"valid"` mandate for `mollie_subscribe(mandate:)`.** Enforcing `"valid"` status in the database matches `mollie_mandated?` and `docs/mandates.md`, which defers subscribing on `pending` mandates until `on_mollie_mandate_created`. Governs `R5`, `R6`.
- **Preserve `mollie_subscribe` idempotency for existing active/pending subscriptions.** When an active or pending local subscription already exists for `name`, `mollie_subscribe` still returns it unchanged after validating the mandate; hosts switching mandates on a running subscription cancel first via `mollie_cancel_subscription`. Governs `R5`, `R7`.

### Requirements

**Payment-Mandate Association**

- R1. `MolliePay::Payment` belongs to `MolliePay::Mandate` (`optional: true`), backed by a nullable indexed `:string` `mandate_id` foreign key on `mollie_pay_payments`, and `MolliePay::Mandate` has many `payments` with `dependent: :nullify`.
- R2. `Payment.record_from_mollie` links `payment.mandate` to the customer's matching `MolliePay::Mandate` for both paid first payments (including newly fetched `valid` or `pending` mandates) and subsequent synced payments whose mandate already exists locally, without changing `on_mollie_*` hook signatures or `NotifyBillableJob` arguments.
- R3. `payment.mandate` is persisted before `NotifyBillableJob` is enqueued for either `:on_mollie_mandate_created` or `:on_mollie_first_payment_paid`, so `mandate.payments` and `payment.mandate` both reflect the link inside those hooks.
- R4. `payment.mandate_id` is write-once across syncs: stale status responses, omitted or `nil` `mandate_id` values, unknown remote mandate IDs, and cross-customer mandate IDs never populate, overwrite, or clear it.

**Targeted Subscription Creation**

- R5. `Billable#mollie_subscribe` accepts an optional `mandate:` keyword (`default: nil`) taking a `MolliePay::Mandate` record and sends its `mollie_id` as `"mandateId"` in the `POST /v2/customers/{customerId}/subscriptions` JSON body when creating a new subscription, omitting `"mandateId"` when `mandate:` is `nil`.
- R6. When `mandate:` is supplied to `mollie_subscribe`, the engine verifies against the database that the mandate belongs to the billable customer (raising `MolliePay::Error`) and currently has status `"valid"` (raising `MolliePay::MandateRequired`), before checking for an existing active subscription or calling Mollie.

**Documentation**

- R7. Document `payment.mandate`, `mollie_subscribe(..., mandate:)`, the idempotent re-authorization workflow in `on_mollie_mandate_created(mandate)` (check `Subscription::ACTIVE_STATUSES` and skip cancellation when the existing subscription already uses `mandate.mollie_id`, rescuing `Mollie::ResourceNotFoundError`), and the upgrade migration command in the engine docs and `CHANGELOG.md`.

### Acceptance Examples

- AE1. Paid first payment with immediately valid mandate
  - **Covers:** `R1`, `R2`, `R3`
  - **Given:** An `open` first payment (`mandate_id: nil`) and a Mollie `paid` response carrying a new `mandateId` whose mandate is `"valid"`.
  - **When:** `ProcessWebhookJob` syncs the payment and enqueued `NotifyBillableJob` jobs run.
  - **Then:** The new `Mandate` is saved, `payment.mandate` points to it, `mandate.payments` includes `payment` inside `on_mollie_mandate_created`, and `payment.mandate` equals that mandate inside `on_mollie_first_payment_paid`.
- AE2. Paid first payment with pending mandate transitioning later
  - **Covers:** `R2`, `R3`
  - **Given:** A paid first payment whose fetched mandate is `"pending"` at webhook time.
  - **When:** `ProcessWebhookJob` runs and later `RefreshPendingMandateJob` observes the mandate become `"valid"`.
  - **Then:** `payment.mandate` is already linked to the `pending` mandate inside `on_mollie_first_payment_paid`, and `mandate.payments` includes `payment` when `on_mollie_mandate_created` fires after refresh.
- AE3. Re-authorizing customer with two valid mandates
  - **Covers:** `R5`, `R6`
  - **Given:** A billable customer with two `"valid"` mandates (`mandate_1` old, `mandate_2` new) and no active/pending subscription for `name: "default"`.
  - **When:** The host calls `mollie_subscribe(..., mandate: mandate_2)`.
  - **Then:** `POST /v2/customers/{customerId}/subscriptions` sends `"mandateId": mandate_2.mollie_id` in the JSON body and creates the local subscription without revoking `mandate_1`.
- AE4. Pending or revoked mandate rejected even when another valid mandate exists
  - **Covers:** `R6`
  - **Given:** A customer with `mandate_1` (`status: "valid"`) and `mandate_2` (`status: "pending"` or `"invalid"` in DB, including a stale in-memory object still showing `"valid"`).
  - **When:** The host calls `mollie_subscribe(..., mandate: mandate_2)`.
  - **Then:** `MolliePay::MandateRequired` is raised and no HTTP request is sent to Mollie.
- AE5. Cross-customer or unsaved mandate rejected
  - **Covers:** `R6`
  - **Given:** A mandate belonging to a different customer, an unsaved `Mandate.new` (with `id: nil` or carrying an existing mandate's `id`), a non-`Mandate` record, or a billable with no `mollie_customer`.
  - **When:** The host calls `mollie_subscribe(..., mandate: other_mandate)`.
  - **Then:** `MolliePay::Error` (`"Mandate does not belong to this customer"`) is raised before checking existing subscriptions or calling Mollie.
- AE6. Recurring payment with existing vs unknown mandate
  - **Covers:** `R2`, `R4`
  - **Given:** A recurring payment response from Mollie carrying `mandateId`.
  - **When:** `Payment.record_from_mollie` runs.
  - **Then:** If that customer has a matching local `Mandate`, `payment.mandate` is linked via `COALESCE` with zero extra API calls; if no matching mandate exists for that customer (or it belongs to another customer), `payment.mandate_id` stays `nil` with no error.

### Scope Boundaries

**Considered and not built (non-goals):**

- **Second SDK-object argument on `on_mollie_*` payment hooks:** Incompatible with ActiveJob `NotifyBillableJob` (PR #147); serializing raw Mollie response payloads into job queues stores sensitive payment details, goes stale across retries, and breaks `assert_enqueued_with` contracts. Revisit only if hosts need specific persisted columns (such as `metadata`) on `MolliePay::Payment`.
- **`mandate_id` column on `MolliePay::Subscription`:** Not requested in #142; live subscription mandate data remains accessible via `subscription.mollie_record.mandate_id`. Revisit if hosts need local SQL queries grouping subscriptions by mandate.
- **Deploy-time backfill of historical `mollie_pay_payments.mandate_id`:** Backfilling during migration would issue N Mollie API calls during deploy; existing rows remain `nil` and backfill opportunistically if later webhooks arrive. Revisit only if a rake task backfill is requested.
- **Re-fetching missing mandates on `:updated` after a transient `Mandate.get` 5xx:** Pre-existing failure window; unconditionally calling `Mandate.get` whenever `payment.mandate_id.nil?` on `:updated` would risk resurrecting intentionally destroyed mandates and conflicts with existing `:updated` tests. Revisit only with a dedicated recovery design that also tracks missed `:on_mollie_first_payment_paid` hooks.
- **Switching an active subscription's mandate in place (`mollie_swap_subscription(mandate:)`):** Separate Mollie Update Subscription capability outside #142; hosts cancel and re-subscribe instead. Revisit as its own enhancement if needed.
- **Upfront `payment:` validation inside `Mandate.record_from_mollie_mandate`:** `payment:` is passed only by `Mandate.record_from_mollie_payment`, which derives `customer` from `payment.customer`, and `Payment#attach_mandate!` already enforces `mandate.persisted?` and customer ownership before mutating stored data. Revisit only if external callers ever pass arbitrary `payment:` objects directly to `Mandate.record_from_mollie_mandate`.
- **Sentinel default to reject explicit `mandate: nil` in `mollie_subscribe`:** Kept `mandate: nil` consistent with every other optional keyword on `Billable` (`start_date: nil`, `method: nil`, `amount: nil`) so wrapper methods can forward `mandate: nil` cleanly; documented `on_mollie_mandate_created(mandate)` as the primary subscribe hook so hosts never pass a `nil` `payment.mandate`. Revisit if maintainers prefer failing closed on explicit `mandate: nil`.

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Nullable UUIDv7 `:string` foreign key with `on_delete: :nullify` and `Mandate has_many :payments, dependent: :nullify`.** Matches `mollie_pay_payments.subscription_id` (`db/migrate/20260315143020_create_mollie_pay_payments.rb`) while ensuring both `mandate.destroy!` and direct SQL deletes nullify `mandate_id` rather than raising `ActiveRecord::InvalidForeignKey`. Governs `R1`.
- KTD2. **Two-path write-once mandate linkage with no DB transaction across Mollie HTTP calls.** Pre-existing local mandates link atomically in `Payment.mollie_coalesce_attributes` via `Mandate.where(customer_id: customer.id, mollie_id: mp.try(:mandate_id)).pick(:id)` when `existing_mandate_id.nil?`, passing `customer:` explicitly because `Syncable.sync_from_mollie` evaluates `coalesce_attributes` before `assign_attributes` on new records. Newly created first-payment mandates link via `Payment#attach_mandate!(mandate)` using `conditional_sync_update!` on `self.class.where(id: id, mandate_id: nil)` with upfront `mandate.persisted?` and `mandate.customer_id == customer_id` guards, called inside `Mandate.record_from_mollie_mandate(mollie_mandate, customer, payment: nil)` immediately after `sync_from_mollie` and before `:on_mollie_mandate_created` is enqueued (rescuing `ActiveRecord::RecordNotFound` if the payment was deleted mid-flight so `:on_mollie_mandate_created` still enqueues). Never fetches mandates before `Payment.sync_from_mollie` so stale and version-mismatched syncs make zero API calls, and keeps `Mandate.record_from_mollie_payment` stubs in `payment_test.rb` intact. Governs `R2`, `R3`, `R4`.
- KTD3. **Single-query atomic mandate guard returning DB-verified `mollie_id` in `Billable#mollie_subscribe`.** Extract a private helper `verify_subscription_mandate!(mandate)`: when `mandate` is `nil`, keep `raise MolliePay::MandateRequired, "No valid mandate on file" unless mollie_mandated?` and return `nil`; when `mandate` is present, first verify `mandate.is_a?(Mandate) && mandate.persisted?` (raising `MolliePay::Error, "Mandate does not belong to this customer"` otherwise), then execute a single `status, mandate_mollie_id = mollie_mandates.where(id: mandate.id).pick(:status, :mollie_id)` query where `status.nil?` raises `MolliePay::Error, "Mandate does not belong to this customer"`, any `status != "valid"` raises `MolliePay::MandateRequired, "Mandate is not valid"`, and otherwise returns the DB-verified `mandate_mollie_id`. Eliminates both a two-query TOCTOU race and any mismatch between verified row and in-memory `mandate.mollie_id`. Governs `R5`, `R6`.
- KTD4. **Forward DB-verified `params[:mandate_id] = mandate_mollie_id` to `Mollie::Customer::Subscription.create`.** Verified against `mollie-api-ruby 4.19.1`: `Mollie::Base.request` strips only `:customer_id` into the path `/v2/customers/:customer_id/subscriptions`, and `Mollie::Util.camelize_keys` serializes `:mandate_id` to `"mandateId"` in the JSON request body, matching `:start_date` and `:webhook_url`. Pin with a WebMock test asserting exact URL and serialized JSON body (present when given, absent when omitted). Governs `R5`.
- KTD5. **Blank-safe `try(:mandate_id)` in `Mandate`.** Guard `mollie_payment.try(:mandate_id).blank?` in `Mandate.record_from_mollie_payment` and `Mandate.refresh_pending_from_mollie_payment` to support minimal test doubles and avoid `WHERE mollie_id IS NULL` queries. Governs `R2`, `R3`, `R4`.
- KTD6. **Fixture isolation.** Keep `test/fixtures/mollie_pay/mandates.yml` at one valid mandate for `acme` (avoiding breakage of `billable_test.rb`'s `mollie_mandate` `.first` assertion), keep `lib/mollie_pay/test_fixtures/payment.json` without `mandateId` (one-off convergence fixture), and create inline unlinked payments/mandates in new tests rather than mutating `acme_first`.

### High-Level Technical Design

```mermaid
sequenceDiagram
    participant Job as ProcessWebhookJob
    participant Pay as Payment.record_from_mollie
    participant Mnd as Mandate
    participant API as Mollie API
    participant Q as NotifyBillableJob

    Job->>Pay: record_from_mollie(mp, expected_version)
    Pay->>Pay: sync_from_mollie (coalesce existing customer mandate if any)
    alt first payment inserted or transitioned to paid
        Pay->>Mnd: record_from_mollie_payment(payment, mp)
        Mnd->>API: GET /v2/customers/:id/mandates/:mandate_id
        API-->>Mnd: Mollie::Customer::Mandate (valid or pending)
        Mnd->>Mnd: record_from_mollie_mandate(mm, customer, payment:)
        Mnd->>Mnd: sync_from_mollie (save Mandate)
        Mnd->>Pay: payment.attach_mandate!(mandate) [COALESCE, sync_version + 1]
        opt mandate inserted or transitioned to valid
            Mnd->>Q: perform_later(owner, :on_mollie_mandate_created, mandate)
        end
        opt mandate pending
            Mnd->>Mnd: RefreshPendingMandateJob.perform_later(mandate)
        end
        Pay->>Q: perform_later(owner, :on_mollie_first_payment_paid, payment)
    end
```

### Assumptions

- Omitting the optional second SDK-object hook argument from #142 is accepted because PR #147 moved webhook hooks into ActiveJob `NotifyBillableJob` after #142 was opened.
- `mollie_subscribe(mandate:)` requires `status == "valid"` in the database (rejecting `"pending"`), matching `mollie_mandated?` and `docs/mandates.md`.
- Existing `mollie_pay_payments` rows remain `mandate_id: nil` after migrating with no deploy-time API backfill.

### Risks & Dependencies

- **`Syncable#build_sync_update_sql` skips `nil` coalesce values while still bumping `sync_version`.** Mitigated by requiring `mandate.persisted?` in `Payment#attach_mandate!` before `conditional_sync_update!` (`KTD2`).
- **Re-authorization while an old subscription is still locally `active`/`pending`.** `mollie_subscribe` returns the existing subscription unchanged (`KTD3`, `R5`), and an unguarded cancel-then-subscribe in `on_mollie_mandate_created` would cancel the new subscription on `NotifyBillableJob` retry; mitigated by documenting an idempotent check against `Subscription::ACTIVE_STATUSES` and `existing.mollie_record.mandate_id` (rescuing `Mollie::ResourceNotFoundError`) before canceling (`R7`).
- **Passing `mandate: payment.mandate` when `payment.mandate` is `nil` or `pending`.** Ruby binds `mandate: nil` to the default `mollie_mandated?` branch, and gating on `payment.mandate&.valid_status?` in `on_mollie_first_payment_paid` drops pending iDEAL/Pay by Bank mandates; mitigated by documenting `on_mollie_mandate_created(mandate)` as the sole safe subscribe hook (`mandate` is guaranteed non-nil and `"valid"`, with `mandate.payments.first_payments.first` available if payment context is needed) (`R7`).
- **Transient DB failure in `attach_mandate!` after a `valid` mandate commits.** A webhook retry heals `payment.mandate_id` via `mollie_coalesce_attributes` on `:updated`, though `:on_mollie_mandate_created` and `:on_mollie_first_payment_paid` do not replay (same commit-then-enqueue window as existing hooks). Mid-flight payment deletion is handled by rescuing `ActiveRecord::RecordNotFound` around `payment.attach_mandate!(mandate)` (`KTD2`).

### Sources & Research

- GitHub Issue #142: "Record the mandate a first payment left and let mollie_subscribe use it"
- Mollie API Reference: Create subscription (`mandateId`), Get payment (`mandateId`, `sequenceType`)
- `mollie-api-ruby 4.19.1`: `lib/mollie/base.rb` (`request`), `lib/mollie/client.rb` (`perform_http_call`), `lib/mollie/util.rb` (`camelize_keys`)
- Institutional learnings: `docs/solutions/logic-errors/hook-lost-when-webhook-job-retries-after-save.md`, `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`, `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`, `docs/solutions/integration-issues/mollie-chargeback-model-api-discovery.md`
- Existing engine patterns: `app/models/mollie_pay/payment.rb`, `app/models/mollie_pay/mandate.rb`, `app/models/mollie_pay/billable.rb`, `app/models/concerns/mollie_pay/syncable.rb`, `db/migrate/20260315143020_create_mollie_pay_payments.rb`, `db/migrate/20261202000002_add_created_at_mollie_to_mollie_pay_payments.rb`

---

## Implementation Units

### U1. Migration and Payment/Mandate Associations

- **Goal:** Add the nullable indexed `:string` `mandate_id` foreign key on `mollie_pay_payments` and wire the bidirectional associations on `Payment` and `Mandate`.
- **Requirements:** `R1`
- **Dependencies:** None
- **Files:**
  - Create `db/migrate/20261203000001_add_mandate_to_mollie_pay_payments.rb`
  - Modify `test/dummy/db/schema.rb`
  - Modify `app/models/mollie_pay/payment.rb`
  - Modify `app/models/mollie_pay/mandate.rb`
  - Modify `test/models/mollie_pay/mandate_test.rb` (catches `dependent: :nullify` FK behavior on `mandate.destroy!`; does not test webhook sync wiring)
- **Approach:**
  1. Add migration using `ActiveRecord::Migration[8.1]` with `add_reference :mollie_pay_payments, :mandate, type: :string, foreign_key: { to_table: :mollie_pay_mandates, on_delete: :nullify }` per `KTD1`.
  2. Run `bin/rails db:migrate` and `bin/rails db:test:prepare` so `test/dummy/db/schema.rb` updates cleanly.
  3. Add `belongs_to :mandate, optional: true` to `MolliePay::Payment` and `has_many :payments, dependent: :nullify` to `MolliePay::Mandate`, preserving model section ordering from `AGENTS.md`.
- **Patterns to follow:** `db/migrate/20260315143020_create_mollie_pay_payments.rb` (`subscription` reference), `app/models/mollie_pay/subscription.rb` (`has_many :payments, dependent: :nullify`).
- **Test scenarios:**
  - Creating a `Payment` without a `mandate` remains valid; assigning a `Mandate` persists `mandate_id` and resolves `payment.mandate` and `mandate.payments`.
  - Calling `mandate.destroy!` on a mandate linked to a payment nullifies `payment.reload.mandate_id` without raising `ActiveRecord::InvalidForeignKey`.
- **Verification:** Migration applies cleanly, `test/dummy/db/schema.rb` includes the indexed `mandate_id` string column and `on_delete: :nullify` foreign key, and association/destroy tests pass.

### U2. Link Payment Mandate During Mollie Sync and Mandate Recording

- **Goal:** Populate `payment.mandate` for both newly fetched first-payment mandates and pre-existing local mandates with write-once `Syncable` semantics, visible before hooks are enqueued.
- **Requirements:** `R2`, `R3`, `R4`
- **Dependencies:** `U1`
- **Files:**
  - Modify `app/models/mollie_pay/payment.rb`
  - Modify `app/models/mollie_pay/mandate.rb`
  - Modify `lib/mollie_pay/test_helper.rb`
  - Modify `test/models/mollie_pay/payment_test.rb` (catches model-level coalesce, `attach_mandate!`, stale/version-mismatch, and cross-customer invariants; misses full HTTP/WebMock webhook orchestration)
  - Modify `test/models/mollie_pay/mandate_test.rb` (catches hook-before-enqueue ordering and `payment:` ownership validation)
  - Modify `test/jobs/mollie_pay/process_webhook_job_test.rb` (catches end-to-end webhook + WebMock + `NotifyBillableJob` + `RefreshPendingMandateJob` integration)
- **Approach:**
  1. In `Payment.mollie_coalesce_attributes`, accept explicit `customer:` and `existing_mandate_id:` keywords and resolve `Mandate.where(customer_id: customer.id, mollie_id: mp.try(:mandate_id)).pick(:id)` when `existing_mandate_id.nil?` per `KTD2`.
  2. Add `Payment#attach_mandate!(mandate)` mirroring `Payment#attach_checkout_url!` with upfront guards (`return self if mandate.nil?`, `mandate.persisted?`, and `mandate.customer_id == customer_id`), updating via `conditional_sync_update!` on `self.class.where(id: id, mandate_id: nil)` per `KTD2`.
  3. In `Mandate.record_from_mollie_mandate(mollie_mandate, customer, payment: nil)`, invoke `payment.attach_mandate!(mandate)` after `sync_from_mollie` and before enqueuing `:on_mollie_mandate_created`, rescuing `ActiveRecord::RecordNotFound` so a mid-flight payment deletion does not drop `:on_mollie_mandate_created`, per `KTD2`.
  4. In `Mandate.record_from_mollie_payment` and `Mandate.refresh_pending_from_mollie_payment`, read `mollie_payment.try(:mandate_id)` with `.blank?` early return and pass `payment: payment` into `record_from_mollie_mandate` per `KTD5`.
  5. Add optional `mandate_id: nil` keyword to `MolliePay::TestHelper#fake_mollie_payment` (keeping `KTD6` fixture constraints intact).
- **Patterns to follow:** `Payment#attach_checkout_url!`, `Payment.mollie_coalesce_attributes` (`subscription_id` and `created_at_mollie`), `test/models/mollie_pay/payment_test.rb` (`Syncable` stale/version-mismatch tests).
- **Test scenarios:**
  - Covers AE1: Paid first payment webhook (both `open -> paid` transition and direct `paid` insert, plus zero-amount first payment) fetches the `valid` mandate, persists `payment.mandate`, and makes `mandate.payments` visible inside `on_mollie_mandate_created` and `payment.mandate` visible inside `on_mollie_first_payment_paid`.
  - Covers AE2: Paid first payment webhook with a `pending` mandate links `payment.mandate` before `on_mollie_first_payment_paid` runs, and preserves the link through `RefreshPendingMandateJob` until `on_mollie_mandate_created` fires.
  - Paid first payment with `mandate_id: nil` leaves `payment.mandate` `nil` with no mandate API call.
  - Covers AE6: Recurring payment links an existing local mandate for the same customer on insert and backfills a `nil` `mandate_id` on update; unknown remote `mandate_id` and another customer's `mandate_id` both leave `payment.mandate_id` `nil`.
  - Write-once & minimal-stub safety: subsequent sync with a different or `nil` `mandate_id` preserves the existing `mandate_id`; `minimal_mp` without `#mandate_id` succeeds without raising.
  - Concurrency & stale protection: stale status response carrying an existing local `mandate_id` does not populate `mandate_id` or bump `sync_version`; version-mismatched tracked sync raises `MolliePay::StaleSyncError` when DB `mandate_id` is `nil` and a local mandate exists, and converges once `mandate_id` is set.
  - `Payment#attach_mandate!`: `nil` is a no-op with no version bump; valid persisted mandate attaches once and bumps `sync_version` once; second call is a no-op with no version bump; unsaved mandate raises `MolliePay::Error` without bumping `sync_version`; foreign-customer mandate raises `MolliePay::Error`.
  - Mid-flight payment deletion: if `payment` is deleted before `Mandate.record_from_mollie_mandate` finishes, `ActiveRecord::RecordNotFound` is rescued and `:on_mollie_mandate_created` still enqueues.
  - Ultra-fast paid first-payment webhook racing with `mollie_pay_first` preserves both `checkout_url` and `mandate_id`; retried webhook after an `attach_mandate!` failure (with `Mandate` already saved) heals `payment.mandate_id` via `COALESCE` on `:updated` without replaying hooks.
- **Verification:** All payment, mandate, and webhook job tests pass with zero fixture regressions.

### U3. Add `mandate:` Option to `Billable#mollie_subscribe`

- **Goal:** Allow hosts to pin a new subscription to a specific valid mandate belonging to the billable customer, sending `"mandateId"` to Mollie.
- **Requirements:** `R5`, `R6`
- **Dependencies:** `U1`
- **Files:**
  - Modify `app/models/mollie_pay/billable.rb`
  - Modify `test/models/mollie_pay/billable_test.rb` (catches unit guard matrix, error classes/messages, idempotency interaction, and WebMock-pinned JSON body serialization on the exact Mollie URL)
- **Approach:**
  1. Add `mandate: nil` to `Billable#mollie_subscribe`.
  2. Replace the top `mollie_mandated?` guard with `mandate_mollie_id = verify_subscription_mandate!(mandate)` per `KTD3` so persistence, customer ownership, and `"valid"` DB status are verified atomically and the DB-sourced `mollie_id` is returned before checking for an existing active/pending subscription or calling Mollie.
  3. Add `params[:mandate_id] = mandate_mollie_id if mandate_mollie_id` before `Mollie::Customer::Subscription.create` per `KTD4`, omitting the key when `mandate` is `nil`.
  4. Pin the live SDK serialization with WebMock tests against `POST https://api.mollie.com/v2/customers/{customerId}/subscriptions` using inline mandates per `KTD6`.
- **Patterns to follow:** `Billable#mollie_subscribe` (`start_date` optional param), `Billable#mollie_revoke_mandate` (mandate ownership errors), `test/lib/mollie_pay/sdk_resource_paths_test.rb` (WebMock request pinning).
- **Test scenarios:**
  - Covers AE3: With two inline `"valid"` mandates on the same customer and no active subscription for that `name`, `mollie_subscribe(..., mandate: second_mandate)` sends `POST https://api.mollie.com/v2/customers/{id}/subscriptions` with JSON body containing `"mandateId": second_mandate.mollie_id` and creates the local subscription (and uses the DB-verified `mollie_id` even if the in-memory `mandate.mollie_id` was modified).
  - Calling `mollie_subscribe` without `mandate:` omits `:mandate_id` (unit stub) and omits `"mandateId"` from the JSON POST body (WebMock).
  - Covers AE4: Passing a `pending` or `invalid` mandate (including one revoked in DB while the Ruby instance is stale `"valid"`) raises `MolliePay::MandateRequired` (`"Mandate is not valid"`) even when another `"valid"` mandate exists on the customer, with zero HTTP calls.
  - Covers AE5: Passing another customer's mandate, an unsaved `Mandate.new` (with `id: nil` OR with `id:` set to an existing valid mandate's id), a non-`Mandate` record, or calling on a billable with no `mollie_customer` raises `MolliePay::Error` (`"Mandate does not belong to this customer"`), with zero HTTP calls.
  - Existing active/pending subscription for `name`: passing a valid mandate returns the existing subscription without calling Mollie; passing an invalid or foreign mandate still raises before returning the existing subscription.
- **Verification:** All `BillableTest` unit and WebMock tests pass, proving `"mandateId"` serialization and omission against the real `mollie-api-ruby` request pipeline.

### U4. Documentation and Changelog

- **Goal:** Document `payment.mandate`, `mollie_subscribe(..., mandate:)`, the re-authorization flow, and the database migration upgrade step.
- **Requirements:** `R7`
- **Dependencies:** `U1`, `U2`, `U3`
- **Files:**
  - Modify `CHANGELOG.md`
  - Modify `README.md`
  - Modify `docs/mandates.md`
  - Modify `docs/api.md`
  - Modify `docs/tutorial.md`
  - Modify `AGENTS.md` (if needed for any new model convention/pattern)
- **Approach:**
  1. Add an entry under `CHANGELOG.md` `## [Unreleased]` -> `### Added` covering `Payment#mandate`, `Mandate#payments`, `mollie_subscribe(..., mandate:)`, and the `bin/rails mollie_pay:install:migrations db:migrate` upgrade instruction.
  2. Document `payment.mandate` and `mollie_subscribe(..., mandate:)` in `README.md`, `docs/api.md`, `docs/mandates.md`, and `docs/tutorial.md`, highlighting:
     - Subscribe from `on_mollie_mandate_created(mandate)` with `mandate: mandate` (the sole safe hook across both immediate and pending mandates; use `mandate.payments.first_payments.first` if payment context is needed).
     - Idempotent re-authorization in `on_mollie_mandate_created(mandate)`: look up any existing local subscription in `MolliePay::Subscription::ACTIVE_STATUSES` for that `name`, return early if `existing.mollie_record.mandate_id == mandate.mollie_id` (rescuing `Mollie::ResourceNotFoundError` so subscriptions Mollie silently dropped still cancel locally), call `mollie_cancel_subscription` otherwise, and then call `mollie_subscribe(..., mandate: mandate)`.
     - Hosts needing unpersisted fields such as `metadata` inside payment hooks use `payment.mollie_record`.
- **Patterns to follow:** Recent entries in `CHANGELOG.md` (PR #171 migration note), `docs/mandates.md` Pay by Bank / pending mandate guidance.
- **Test expectation:** none -- documentation-only unit; verified by full test suite and RuboCop remaining clean.
- **Verification:** Docs accurately match implemented signatures, error classes, and migration instructions, with no dead examples or contradictory guidance.

---

## Verification Contract

| Check | Command | Pass Signal |
|---|---|---|
| Schema migration | `bin/rails db:migrate && bin/rails db:test:prepare` | Exits 0; `test/dummy/db/schema.rb` cleanly reflects `2026_12_03_000001` |
| Full test suite | `bin/rails test` | Exits 0; 0 failures, 0 errors, 0 skips |
| Lint / style | `bin/rubocop` | Exits 0; 0 offenses across all files |

---

## Definition of Done

| Scope | Criterion |
|---|---|
| `U1` | Nullable `:string` `mandate_id` FK (`on_delete: :nullify`) migrated and reflected in `test/dummy/db/schema.rb`; `Payment#mandate` and `Mandate#payments` (`dependent: :nullify`) tested |
| `U2` | First payments (`valid` and `pending` mandates) and recurring payments link `payment.mandate` via `KTD2`/`KTD5` without holding a DB lock across HTTP or regressing `Syncable` guarantees; hooks see the link |
| `U3` | `Billable#mollie_subscribe(mandate:)` enforces ownership + DB `"valid"` status atomically and is WebMock-pinned for `"mandateId"` presence and omission |
| `U4` | `CHANGELOG.md`, `README.md`, `docs/mandates.md`, `docs/api.md`, and `docs/tutorial.md` updated consistently |
| Global | `bin/rails test` and `bin/rubocop` pass with 0 offenses; no abandoned or experimental code left in the working tree; no unintended fixture changes (`KTD6`) |
