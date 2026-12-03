---
title: Store Mollie Created Timestamp on Payments - Plan
type: feat
date: 2026-12-02
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Store Mollie Created Timestamp on Payments - Plan

## Goal Capsule

- **Objective:** Host applications can read when Mollie created each payment (`created_at_mollie`) locally, including recurring subscription payments recorded later by delayed webhooks or syncs, without relying on or mutating the engine row's `created_at`.
- **Means:** Add a nullable `created_at_mollie` datetime column to `mollie_pay_payments` and populate it as a write-once field from `mp.created_at` during payment sync and checkout creation (KTD1, KTD2).
- **Authority hierarchy:** Product Contract requirements govern behavior; Planning Contract KTDs govern mechanism within those requirements; Implementation Units execute without changing either.
- **Execution profile:** Lightweight, single PR targeting `master` (`Fixes #139`).
- **Stop conditions:** Stop if existing `Syncable` convergence or webhook tests reveal an incompatible timestamp-casting or fixture assumption that changes external behavior.
- **Ownership:** `ce-work` implements and verifies all units locally; LFG drives review and shipping.

## Product Contract

### Summary

Add a nullable `created_at_mollie` datetime column to `mollie_pay_payments` (matching the existing `mollie_pay_chargebacks.created_at_mollie` convention), populate it from Mollie's `createdAt` in `Payment.record_from_mollie` and `Billable#persist_created_mollie_payment`, and document the column and migration in `CHANGELOG.md` and `docs/webhooks.md`.

### Problem Frame

`Payment.record_from_mollie` currently discards Mollie's `createdAt` timestamp, leaving only the local ActiveRecord `created_at` recorded when the engine first inserted the row. For checkout payments those timestamps match, but for subscription recurring payments processed after a delayed, retried, or missed webhook, `created_at` reflects the sync date rather than when Mollie created the payment. Hosts deriving billing periods from recurring payment dates have no accurate local timestamp without manually overwriting `created_at`.

### Requirements

**Schema and persistence**

- R1. `mollie_pay_payments` has a nullable `created_at_mollie` `:datetime` column added by an engine migration, matching `mollie_pay_chargebacks.created_at_mollie` without backfilling existing rows.
- R2. `Payment.record_from_mollie` records `mp.created_at` into `created_at_mollie` when inserting a payment and fills a `nil` `created_at_mollie` when updating an existing payment, without overwriting a non-nil `created_at_mollie` or clearing it when `mp.created_at` is absent or `nil`.
- R3. `Payment.record_from_mollie` preserves `MolliePay::Syncable` concurrency and stale-response guarantees with `created_at_mollie`: strictly stale statuses leave `created_at_mollie` untouched, and a tracked `expected_version:` mismatch raises `MolliePay::StaleSyncError` when `created_at_mollie` is still `nil` and incoming `mp.created_at` is present, while converging once populated.
- R4. `Billable#mollie_pay_once` and `Billable#mollie_pay_first` store `mp.created_at` into `created_at_mollie` when inserting the payment from Mollie's create response, leaving `created_at_mollie` as `nil` when a test stub omits `created_at` and preserving the webhook-first collision path.

**Documentation**

- R5. `CHANGELOG.md` records `created_at_mollie` on `MolliePay::Payment` and its migration upgrade command under `## [Unreleased]`, and `docs/webhooks.md` notes `created_at_mollie` alongside the write-once payment timestamps.

### Scope Boundaries

- **Non-goal (other models):** Adding `created_at_mollie` to `Subscription`, `Refund`, `Mandate`, or `SalesInvoice` is out of scope for issue #139.
- **Considered and not built (historical backfill):** Backfilling `created_at_mollie` for pre-existing payment rows via Mollie API requests during migration is not built because migrations must not make network calls and hosts can re-sync rows explicitly if needed; revisit only if hosts request a rake task.
- **Considered and not built (database index on `created_at_mollie`):** No index is added on `mollie_pay_payments.created_at_mollie` because no engine query filters or orders by it and adding one would penalize every payment insert; revisit only if an engine scope queries `created_at_mollie`.
- **Considered and not built (backfilling `created_at_mollie` inside `Payment#attach_checkout_url!`):** On a webhook-first insert race, `Payment.record_from_mollie` already received Mollie's `createdAt` from `GET /v2/payments/:id`, so widening `attach_checkout_url!`'s signature adds public API surface without closing a live gap; revisit only if a webhook source without `createdAt` is introduced.

## Planning Contract

### Key Technical Decisions

- KTD1. **Populate `created_at_mollie` through `Payment.mollie_coalesce_attributes` using `mp.try(:created_at)`.** Putting `created_at_mollie` in `coalesce_attributes` automatically gives write-once `COALESCE("created_at_mollie", ?)` SQL semantics on existing rows, casts both `Time` instances (returned by `mollie-api-ruby`) and ISO-8601 strings via `Syncable#cast_sync_value`, skips `nil` values cleanly, and participates in `coalesce_attributes_settled?` so tracked version-mismatched syncs retry to fill a missing `created_at_mollie` and converge once populated. Using `mp.try(:created_at)` prevents `NoMethodError` on minimal test doubles. Governs R2, R3.
- KTD2. **Assign `created_at_mollie: mp.try(:created_at)` in `Billable#persist_created_mollie_payment` on insert.** `Mollie::Payment.create` already returns `createdAt`, so storing it immediately keeps newly created checkout payments consistent with webhook-synced payments before any webhook arrives, without modifying `Payment#attach_checkout_url!`. Governs R4.
- KTD3. **Populate `created_at_mollie` on payment fixtures and add optional `created_at: nil` to `TestHelper#fake_mollie_payment`.** Payment fixtures (`test/fixtures/mollie_pay/payments.yml`) model already-synced records tested against `lib/mollie_pay/test_fixtures/payment.json` (which carries `createdAt`); giving them `created_at_mollie` preserves realistic duplicate-webhook convergence behavior in `ProcessWebhookJobTest`, matching `test/fixtures/mollie_pay/chargebacks.yml`. Keeping `fake_mollie_payment`'s new `created_at:` keyword optional and defaulting to `nil` preserves backward compatibility for host test suites. Governs R2, R3, R4.

### Sources & Research

- `app/models/mollie_pay/chargeback.rb` (`created_at_mollie` naming convention and datetime casting via `type_for_attribute`) and `test/fixtures/mollie_pay/chargebacks.yml`.
- `app/models/mollie_pay/payment.rb` (`mollie_coalesce_attributes`, `record_from_mollie`) and `app/models/concerns/mollie_pay/syncable.rb` (`build_sync_update_sql`, `coalesce_attributes_settled?`, `cast_sync_value`).
- `app/models/mollie_pay/billable.rb` (`persist_created_mollie_payment`).
- `db/migrate/20260317194500_add_authorized_at_to_mollie_pay_payments.rb` and `db/migrate/20261202000001_add_sync_version_to_mollie_pay_tables.rb` (ActiveRecord 8.1 migration conventions).
- `lib/mollie_pay/test_fixtures/payment.json` (verified `Mollie::Payment` parses `"createdAt": "2026-03-15T12:00:00+00:00"` into a `Time` instance).
- `test/jobs/mollie_pay/process_webhook_job_test.rb` (duplicate paid webhook convergence test against `mollie_pay_payments(:acme_first)`).
- `docs/solutions/integration-issues/mollie-chargeback-model-api-discovery.md` (`created_at_mollie` naming precedent).

## Implementation Units

### U1. Add `created_at_mollie` column and persist Mollie's `createdAt` on payments

- **Goal:** Add the nullable `created_at_mollie` datetime column to `mollie_pay_payments` and store `mp.created_at` in `Payment.record_from_mollie` and `Billable#persist_created_mollie_payment` with full test coverage.
- **Requirements:** R1, R2, R3, R4
- **Dependencies:** none
- **Files:**
  - `db/migrate/20261202000002_add_created_at_mollie_to_mollie_pay_payments.rb` (create)
  - `test/dummy/db/schema.rb` (update via migration)
  - `app/models/mollie_pay/payment.rb` (modify)
  - `app/models/mollie_pay/billable.rb` (modify)
  - `lib/mollie_pay/test_helper.rb` (modify)
  - `test/fixtures/mollie_pay/payments.yml` (modify)
  - `test/models/mollie_pay/payment_test.rb` (modify) — catches model sync, write-once `COALESCE`, stale rejection, and `expected_version` convergence; misses HTTP SDK JSON parsing.
  - `test/models/mollie_pay/billable_test.rb` (modify) — catches checkout-creation persistence via `mollie_pay_once`/`mollie_pay_first` and WebMock SDK parsing; misses webhook job retry loop.
  - `test/jobs/mollie_pay/process_webhook_job_test.rb` (modify) — catches end-to-end WebMock `GET /v2/payments/:id` SDK parsing into `created_at_mollie` and concurrent duplicate convergence; misses live Mollie API responses.
- **Approach:**
  1. Create an `ActiveRecord::Migration[8.1]` migration adding nullable `:datetime` column `:created_at_mollie` to `:mollie_pay_payments` and migrate the dummy test database to update `test/dummy/db/schema.rb`.
  2. Update `Payment.mollie_coalesce_attributes` per KTD1 to include `created_at_mollie` when `mp.try(:created_at)` is present.
  3. Update `Billable#persist_created_mollie_payment` per KTD2 to assign `created_at_mollie: mp.try(:created_at)` before `Payment.save_new_mollie_record`.
  4. Update `test/fixtures/mollie_pay/payments.yml` and `TestHelper#fake_mollie_payment` per KTD3, and extend `stub_mollie_payment` in `test/models/mollie_pay/payment_test.rb` with an optional `created_at: nil` keyword.
- **Execution note:** After applying the migration, add failing tests for `created_at_mollie` persistence before modifying `app/models/mollie_pay/payment.rb` and `app/models/mollie_pay/billable.rb`.
- **Patterns to follow:** `db/migrate/20260317194500_add_authorized_at_to_mollie_pay_payments.rb`, `app/models/mollie_pay/payment.rb` (`mollie_coalesce_attributes` for `subscription_id` and transition timestamps), and `test/models/mollie_pay/payment_test.rb` (`record_from_mollie raises StaleSyncError instead of converging when a version-mismatched sync would fill subscription_id`).
- **Test scenarios:**
  - Happy path (insert): `Payment.record_from_mollie` with `created_at` set to an earlier `Time` (and with an ISO-8601 string) inserts a new payment whose `created_at_mollie` equals Mollie's timestamp rather than the later local `created_at`.
  - Happy path (existing nil backfill): `Payment.record_from_mollie` on an existing payment with `created_at_mollie: nil` fills `created_at_mollie` from `mp.created_at`.
  - Edge case (write-once preservation): `Payment.record_from_mollie` on an existing payment with `created_at_mollie` already set preserves the original timestamp when a subsequent response carries either a different `created_at` or `nil`, and does not raise when the incoming stub does not respond to `created_at`.
  - Edge case (stale status rejection): A strictly stale status response (`open` landing on `paid` with `created_at_mollie: nil`) leaves `created_at_mollie` untouched and bumps neither status nor `sync_version`.
  - Concurrency (`expected_version:` convergence): On a version-mismatched `paid` sync where the local row still has `created_at_mollie: nil` and `mp.created_at` is present, `Payment.record_from_mollie(mp, expected_version: ...)` raises `MolliePay::StaleSyncError`; once `created_at_mollie` is populated, the same version-mismatched duplicate returns the reloaded row without raising.
  - Integration (`Billable` checkout creation): `mollie_pay_once` via `webmock_mollie_payment_create` (real `Mollie::Payment` parsed from `payment.json`) and `mollie_pay_first` via `fake_mollie_payment(created_at: ...)` persist `created_at_mollie`, while `fake_mollie_payment` without `created_at` leaves it `nil`.
  - Integration (`ProcessWebhookJob`): Processing a webhook for a new recurring payment via WebMock `GET /v2/payments/:id` persists the `createdAt` from Mollie's JSON fixture into `payment.created_at_mollie`, and the existing identical-concurrent-paid-webhooks test still short-circuits in 1 GET call.
- **Verification:** The new and existing payment, Billable, and webhook job tests pass, schema matches migrations cleanly, and RuboCop reports zero offenses.

### U2. Document `created_at_mollie` in changelog and webhook guide

- **Goal:** Document the new `created_at_mollie` attribute, its write-once semantics, and the required migration step for upgrading hosts.
- **Requirements:** R5
- **Dependencies:** U1
- **Files:**
  - `CHANGELOG.md` (modify)
  - `docs/webhooks.md` (modify)
- **Approach:**
  1. Add a concise entry under `## [Unreleased]` -> `### Added` in `CHANGELOG.md` describing `MolliePay::Payment#created_at_mollie`, its population from Mollie's `createdAt` in `record_from_mollie` and checkout creation, and the upgrade migration command (`bin/rails mollie_pay:install:migrations db:migrate`).
  2. Update the write-once timestamps paragraph in `docs/webhooks.md` to mention `created_at_mollie` alongside transition timestamps.
- **Test scenarios:** Test expectation: none -- documentation-only changes with no runtime behavior.
- **Verification:** Both markdown files accurately match the implemented column name, migration requirement, and write-once behavior, and the full suite plus RuboCop pass.

## Verification Contract

| Check | Command | Required outcome |
|---|---|---|
| Dummy DB migration | `bin/rails db:migrate` | Migration applies cleanly and updates `test/dummy/db/schema.rb` with `created_at_mollie` |
| Targeted tests | `bin/rails test test/models/mollie_pay/payment_test.rb test/models/mollie_pay/billable_test.rb test/jobs/mollie_pay/process_webhook_job_test.rb` | 0 failures, 0 errors, 0 skips |
| Full test suite | `bin/rails test` | 0 failures, 0 errors, 0 skips |
| Linter | `bin/rubocop` | 0 offenses across all inspected files |

## Definition of Done

- All requirements R1 through R5 and units U1 through U2 are implemented and verified.
- `test/dummy/db/schema.rb` reflects migration `20261202000002_add_created_at_mollie_to_mollie_pay_payments.rb` cleanly.
- Full `bin/rails test` and `bin/rubocop` pass with zero failures and zero offenses.
- No abandoned or experimental files remain in the working tree or diff.
