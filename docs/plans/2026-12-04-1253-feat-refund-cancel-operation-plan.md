---
title: Refund Cancel Operation - Plan
type: feat
date: 2026-12-04
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Refund Cancel Operation - Plan

## Goal Capsule

- **Objective:** Host apps can cancel a queued or pending Mollie refund for a billable customer without risking cross-customer cancellation, canceling non-cancelable refunds, or regressing already-settled refund statuses.
- **Means:** Expose `Billable#mollie_cancel_refund(refund)` backed by database-verified Mollie IDs, a live `Mollie::Payment::Refund.get` status check, nested `Mollie::Payment::Refund.delete`, and SQL-guarded `Refund#mark_canceled!` via `MolliePay::Syncable` (KTD1–KTD4).
- **Authority:** Product Contract (`R1`–`R9`) governs behavior; Planning Contract (`KTD1`–`KTD5`) governs mechanism; `AGENTS.md` and `docs/solutions/` non-negotiables override convenience.
- **Execution profile:** Single PR on a fresh feature branch from `master` (closes `#80`), zero database migrations.
- **Stop conditions:** Stop if `bin/rails test` or `bin/rubocop` fails, if any top-level `Mollie::Refund` single-resource call appears (`test/lib/mollie_pay/sdk_resource_paths_test.rb`), or if any HTTP call runs inside a DB transaction.
- **Ship ownership:** `ce-work` implements and commits locally; `lfg` runs simplify, code review, commit/push/PR, and pipeline CI babysit; merging stays with the user.

---

## Product Contract

### Summary

Add refund cancellation to `MolliePay::Billable` via `mollie_cancel_refund(refund)` using Mollie's Cancel Payment Refund endpoint (`DELETE /v2/payments/{paymentId}/refunds/{refundId}`). Verify customer ownership and pick authoritative Mollie IDs from the database, verify live status at Mollie before issuing `DELETE` (converging idempotently if already `"canceled"` at Mollie), transition the local `MolliePay::Refund` through `Syncable#conditional_sync_update!`, and ship a matching `stub_mollie_refund_cancel` test helper and documentation.

### Problem Frame

Mollie executes refunds after a two-hour delay, during which a refund stays `queued` or `pending` and can still be canceled. `MolliePay::Refund` already recognizes `"canceled"` in `STATUSES` and `ALLOWED_FROM`, and `Billable` already provides `mollie_cancel_payment` and `mollie_cancel_subscription`, but hosts have no engine API to cancel a refund and must reach into the raw Mollie SDK without ownership checks or `Syncable` race protection.

### Key Decisions

- **No database migration (`canceled_at` omitted)** — `mollie_pay_refunds` stays schema-unchanged (matching its existing lack of `failed_at` and avoiding an unnecessary upgrade migration for hosts). Governs R5.
- **No new `on_mollie_refund_canceled` hook** — matches `mollie_cancel_payment` and `mollie_revoke_mandate` (and existing `Refund.record_from_mollie` tests asserting canceled refunds fire no hook). Governs R5.
- **Idempotent convergence when live status is already `"canceled"`** — retries after a post-`DELETE` timeout/DB error or Dashboard cancellations converge locally via `mark_canceled!` instead of stranding the local row permanently (matching `Billable#cancel_subscription_on_mollie`). Governs R5.

### Requirements

**Error and model contract**

- R1. `MolliePay::RefundNotCancelable < MolliePay::Error` is defined in `lib/mollie_pay/errors.rb`.
- R2. `MolliePay::Refund` defines `CANCELABLE_STATUSES = %w[ queued pending ].freeze`, `scope :canceled`, `canceled?`, and `mark_canceled!`.
- R3. `Refund#mark_canceled!` performs a single conditional SQL update via `Syncable#conditional_sync_update!(from_status: ALLOWED_FROM.fetch("canceled"), attributes: { status: "canceled" })` and returns reloaded `self`, leaving terminal statuses (`refunded`, `failed`, `canceled`) untouched if a concurrent webhook already transitioned the row.

**Billable refund cancellation**

- R4. `Billable#mollie_cancel_refund(refund)` verifies in the database that `refund` is a persisted `MolliePay::Refund` with unchanged `id` belonging to a payment owned by `self.mollie_customer`, picking `[ refund_mollie_id, payment_mollie_id ]` from the joined database rows and raising `MolliePay::Error` before any Mollie HTTP request if ownership fails or either picked Mollie ID is blank (including `nil`, non-`Refund`, unsaved records, mutated `id`, or missing `mollie_customer`).
- R5. `Billable#mollie_cancel_refund(refund)` fetches live state via `Mollie::Payment::Refund.get(refund_mollie_id, payment_id: payment_mollie_id)` using the database-picked IDs. If live `status == "canceled"`, it skips `DELETE` and converges locally via `refund.mark_canceled!`. If live status is not in `Refund::CANCELABLE_STATUSES` (`processing`, `refunded`, `failed`), it raises `MolliePay::RefundNotCancelable` (citing `refund_mollie_id`) without calling `DELETE` or modifying local state. Otherwise (`queued` or `pending`), it calls `Mollie::Payment::Refund.delete(refund_mollie_id, payment_id: payment_mollie_id)` and transitions the local record via `refund.mark_canceled!`, returning the reloaded `MolliePay::Refund`.
- R6. No database transaction or row lock is held across either Mollie HTTP request (`GET` or `DELETE`), and all Mollie SDK calls use the nested `Mollie::Payment::Refund` class so `test/lib/mollie_pay/sdk_resource_paths_test.rb` remains green.

**Test helpers and documentation**

- R7. `MolliePay::TestHelper` adds `stub_mollie_refund_cancel(status: "queued", &block)` matching the existing capture and refund method-level stub signatures.
- R8. WebMock URL-pinned tests prove the exact `GET` and `DELETE /v2/payments/{paymentId}/refunds/{refundId}` paths, both cancelable statuses (`queued` and `pending`), idempotent convergence when live status is `"canceled"` (no `DELETE` call), non-cancelable statuses (`processing`, `refunded`, `failed`), ownership and tamper resistance (other customer, mutated in-memory `mollie_id`/`payment_id`/`payment.mollie_id`, mutated `id`, blank payment `mollie_id`, unsaved refund, `nil`, missing customer), Mollie HTTP error propagation (`422` / `404` on `DELETE` leaving local status unchanged), and `Syncable` race protection when a refund turns `refunded` mid-flight.
- R9. `README.md`, `docs/api.md`, `docs/testing.md`, and `CHANGELOG.md` document `mollie_cancel_refund`, `MolliePay::RefundNotCancelable`, `Refund.canceled`, `Refund#canceled?`, and `stub_mollie_refund_cancel`.

### Acceptance Examples

- AE1. **Cancelable refund succeeds** (Covers R2, R3, R5, R6)
  - **Given:** An `Organization` owning a paid payment (`tr_abc`) with a local `queued` refund (`re_xyz`), and Mollie returns `status: "queued"` (or `"pending"`) on `GET` and `204` on `DELETE /v2/payments/tr_abc/refunds/re_xyz`.
  - **When:** `organization.mollie_cancel_refund(refund)` is called.
  - **Then:** `DELETE /v2/payments/tr_abc/refunds/re_xyz` executes, `refund.reload.status` becomes `"canceled"`, `refund.canceled?` is `true`, and the reloaded `refund` is returned.
- AE2. **Non-cancelable live status raises without calling DELETE** (Covers R1, R5)
  - **Given:** A local `queued` refund whose live Mollie status is `"processing"`, `"refunded"`, or `"failed"`.
  - **When:** `organization.mollie_cancel_refund(refund)` is called.
  - **Then:** `MolliePay::RefundNotCancelable` is raised, no `DELETE` request is made, and the local refund status stays unchanged.
- AE3. **Already-canceled live refund converges idempotently** (Covers R3, R5)
  - **Given:** A local `queued` (or `pending`) refund whose live Mollie status is already `"canceled"` (e.g., retry after post-`DELETE` timeout or canceled in Mollie Dashboard).
  - **When:** `organization.mollie_cancel_refund(refund)` is called.
  - **Then:** No `DELETE` request is made, local `refund` transitions to `"canceled"`, and the reloaded `refund` is returned.
- AE4. **Ownership and in-memory tampering rejected or pinned to DB IDs** (Covers R4, R5)
  - **Given:** A foreign refund, an unsaved refund, a refund with mutated `id`, `nil`, or a billable with no `mollie_customer` — OR an owned refund whose in-memory `mollie_id`, `payment_id`, or `payment.mollie_id` was mutated.
  - **When:** `organization.mollie_cancel_refund(...)` is called.
  - **Then:** Unauthorized / mutated-`id` / blank-ID calls raise `MolliePay::Error` with zero HTTP requests; mutated in-memory `mollie_id`/`payment_id` on an owned refund still targets the database-verified `GET` and `DELETE` URLs.
- AE5. **Concurrent webhook race does not regress terminal status** (Covers R3, R5, R6)
  - **Given:** A refund whose live status is `"queued"`, and a concurrent writer transitions the DB row to `"refunded"` (with `refunded_at` set) while `DELETE` is in flight.
  - **When:** `refund.mark_canceled!` runs after `DELETE`.
  - **Then:** `conditional_sync_update!` matches 0 rows, `refund` reloads to `"refunded"` with `refunded_at` intact, and status does not regress to `"canceled"`.

### Scope Boundaries

- No `has_many :mollie_refunds` association is added to `Billable` (not requested by `#80`; ownership checks query `Refund` scoped to `mollie_payments`).
- No `canceled_at` migration or `sync_version` column on `mollie_pay_refunds`.
- No `on_mollie_refund_canceled` callback hook.
- No `webmock_mollie_refund_cancel` public helper on `MolliePay::TestHelper` (matches `mollie_capture`, `mollie_release_authorization`, `mollie_revoke_mandate`, and `mollie_cancel_payment`; engine tests pin URLs directly with WebMock `stub_request`).

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Database-picked Mollie IDs in `verify_refund_ownership!(refund)`.** Require `refund.is_a?(Refund) && refund.persisted? && !refund.id_changed?`, then query `Refund.joins(:payment).where(id: refund.id, payment_id: mollie_payments.select(:id)).pick(Refund.arel_table[:mollie_id], Payment.arel_table[:mollie_id])`. Raise `MolliePay::Error` if either picked value is blank, and return `[ refund_mollie_id, payment_mollie_id ]`. Passing those database-verified IDs directly into `Mollie::Payment::Refund.get` and `.delete` binds both HTTP calls to the authorized DB row, prevents in-memory `mollie_id`/`payment_id` tampering, guards against a nullable `payment.mollie_id`, avoids an extra `SELECT` for `refund.payment`, and matches `Billable#verify_subscription_mandate!` (`app/models/mollie_pay/billable.rb:319-330`).
- KTD2. **Explicit `CANCELABLE_STATUSES = %w[ queued pending ].freeze` live status check.** `Mollie::Refund` in `mollie-api-ruby 4.19.1` exposes `.status`, `.queued?`, and `.pending?`, but no `.cancelable?` predicate (unlike `Mollie::Payment`). Checking `mollie_refund.status == "canceled"` first (for idempotent convergence) and then `Refund::CANCELABLE_STATUSES.include?(mollie_refund.status)` matches Mollie's OpenAPI spec (`mollie/openapi@29d3dc4`, 2026-12-03) and works identically on real SDK objects and `OpenStruct` fakes.
- KTD3. **Nested `Mollie::Payment::Refund.get`/`.delete` without `idempotency_key:` and propagating `DELETE` errors.** `Mollie::Base.resource_name` only builds `/v2/payments/{paymentId}/refunds/{refundId}` on the nested `Mollie::Payment::Refund` class (`docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`). HTTP `DELETE` is inherently idempotent and matches `mollie_cancel_payment` / `mollie_revoke_mandate`. Propagating `422`/`404` errors from `DELETE` ensures a refund that transitioned into `processing` between `GET` and `DELETE` is not falsely marked `canceled` locally; callers retrying after a transient failure converge cleanly through the `"canceled"` live-status branch.
- KTD4. **SQL-guarded `Refund#mark_canceled!` using `Syncable#conditional_sync_update!`.** Delegates directly to `conditional_sync_update!(from_status: ALLOWED_FROM.fetch("canceled"), attributes: { status: "canceled" })` and returns `self`, matching `Payment#mark_canceled!` (`app/models/mollie_pay/payment.rb:133-140`) and `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`.
- KTD5. **Method-level helper `stub_mollie_refund_cancel(status: "queued", &block)`.** Stubs `Mollie::Payment::Refund.get` (returning `fake_mollie_refund(status: status)`) and `Mollie::Payment::Refund.delete` (`{}`), mirroring `stub_mollie_capture_create(status:)` (`lib/mollie_pay/test_helper.rb:173-178`).

### Risks & Dependencies

- **TOCTOU window between `GET` and `DELETE`:** Because `mollie_cancel_refund` performs live `GET` followed by `DELETE` (matching `mollie_cancel_payment`), a refund transitioning to `processing` or being canceled concurrently between the two requests can still return `Mollie::RequestError` (`422`) or `Mollie::ResourceNotFoundError` (`404`) from `DELETE`. Propagating the error leaves local state intact, and retrying `mollie_cancel_refund` converges cleanly if the refund was canceled or raises `MolliePay::RefundNotCancelable` if it entered `processing`.

### Implementation Constraints

- Follow `AGENTS.md`: no service objects, Minitest + fixtures only, expanded conditionals over mid-method guard clauses, strict method ordering (`constants -> associations -> validations -> scopes -> class methods -> public instance methods -> private`).
- Verify `test/lib/mollie_pay/sdk_resource_paths_test.rb` stays green (never reference top-level `Mollie::Refund.get` or `Mollie::Refund.delete`).

### Sources / Research

- GitHub issue `#80` (`feat: Add refund cancel operation`, verified against `mollie/openapi@29d3dc4`).
- `app/models/mollie_pay/refund.rb:1-61`, `app/models/mollie_pay/payment.rb:133-140`, `app/models/mollie_pay/billable.rb:188-235,310-346,394-403`.
- `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`.
- `docs/solutions/logic-errors/hook-fires-twice-when-two-writers-see-the-same-transition.md`.
- `lib/mollie_pay/test_helper.rb:146-196`.

---

## Implementation Units

### U1. Error class and Refund model cancellation API

- **Goal:** Add `MolliePay::RefundNotCancelable` and `Refund` cancelable constants, scope, predicate, and conditional `mark_canceled!`.
- **Requirements:** R1, R2, R3
- **Files:** `lib/mollie_pay/errors.rb`, `app/models/mollie_pay/refund.rb`, `test/models/mollie_pay/refund_test.rb`
- **Approach:** Add `class RefundNotCancelable < Error; end` alongside `PaymentNotCancelable` in `lib/mollie_pay/errors.rb`. In `app/models/mollie_pay/refund.rb`, define `CANCELABLE_STATUSES = %w[ queued pending ].freeze`, `scope :canceled`, `mark_canceled!` (KTD4), and `canceled?` following the model method-ordering convention.
- **Test Scenarios:** `Refund#canceled?` true/false; `Refund.canceled` scope inclusion/exclusion; `Refund#mark_canceled!` transitions `queued`, `pending`, and `processing` to `canceled` and returns `self`; `Refund#mark_canceled!` leaves `refunded` (with `refunded_at` intact) and `failed` untouched and returns reloaded `self`.
- **Verification:** `bin/rails test test/models/mollie_pay/refund_test.rb`

### U2. Billable#mollie_cancel_refund and TestHelper support

- **Goal:** Implement `Billable#mollie_cancel_refund(refund)` with database-picked ownership IDs, live-status check, idempotent `"canceled"` convergence, nested-endpoint `DELETE`, and `Syncable` update, plus `stub_mollie_refund_cancel`.
- **Requirements:** R4, R5, R6, R7, R8
- **Files:** `app/models/mollie_pay/billable.rb`, `lib/mollie_pay/test_helper.rb`, `test/models/mollie_pay/billable_test.rb`, `test/lib/mollie_pay/test_helper_test.rb`
- **Approach:** Add `mollie_cancel_refund(refund)` next to `mollie_refund` in `app/models/mollie_pay/billable.rb` and private `verify_refund_ownership!(refund)` returning `[ refund_mollie_id, payment_mollie_id ]` (KTD1–KTD3). Add `stub_mollie_refund_cancel(status: "queued", &block)` to `lib/mollie_pay/test_helper.rb` (KTD5). Cover every Acceptance Example (AE1–AE5) plus `422`/`404` propagation on `DELETE`, tampered in-memory `mollie_id`/`payment_id`/`payment.mollie_id`/`id`, blank payment `mollie_id`, unsaved refund, `nil` argument, and billable with no customer.
- **Test Scenarios:** WebMock URL-pinned `GET` + `DELETE /v2/payments/:payment_id/refunds/:refund_id` for both `queued` and `pending` refunds; live `"canceled"` skips `DELETE` and converges locally; `RefundNotCancelable` raised with zero `DELETE` calls for `processing`, `refunded`, and `failed`; ownership rejection for other customer's refund, mutated `id`, blank payment `mollie_id`, unsaved `Refund.new`, `nil`, and customer-less billable; mutated in-memory `refund.mollie_id`, `refund.payment_id`, and `refund.payment.mollie_id` still target database-verified URLs; HTTP 422/404 from `DELETE` propagates without canceling locally; concurrent transition to `refunded` during `DELETE` keeps `refunded` and `refunded_at`; `stub_mollie_refund_cancel` helper tests (default `"queued"`, `"pending"`, and non-cancelable `status: "processing"` override).
- **Verification:** `bin/rails test test/models/mollie_pay/billable_test.rb test/lib/mollie_pay/test_helper_test.rb test/lib/mollie_pay/sdk_resource_paths_test.rb`

### U3. Documentation and changelog updates

- **Goal:** Document `mollie_cancel_refund`, `MolliePay::RefundNotCancelable`, `Refund.canceled`/`canceled?`, and `stub_mollie_refund_cancel`.
- **Requirements:** R9
- **Files:** `README.md`, `docs/api.md`, `docs/testing.md`, `CHANGELOG.md`
- **Approach:** Add `current_organization.mollie_cancel_refund(refund)` to `README.md` under `### Cancel, update, and refund`; add `MolliePay::Refund.canceled` to `docs/api.md` scopes and `MolliePay::RefundNotCancelable` to `docs/api.md` errors; add `stub_mollie_refund_cancel` to `docs/testing.md`; add concise `### Added` entries under `## [Unreleased]` in `CHANGELOG.md`.
- **Test Scenarios:** Documentation-only unit; verify full test suite and RuboCop stay clean.
- **Verification:** `bin/rails test && bin/rubocop`

---

## Verification Contract

| Check | Command | Required outcome |
|---|---|---|
| Unit & integration tests | `bin/rails test` | 0 failures, 0 errors, 0 skips |
| Nested SDK path guard | `bin/rails test test/lib/mollie_pay/sdk_resource_paths_test.rb` | 0 offenders |
| Linter & style | `bin/rubocop` | 0 offenses |

---

## Definition of Done

- All units (`U1`–`U3`) implemented and traced to `R1`–`R9` with no dead-end or abandoned-attempt code left in the diff.
- Every Acceptance Example (`AE1`–`AE5`) proven by automated Minitest tests using WebMock URL pinning for Mollie API paths.
- `bin/rails test` and `bin/rubocop` pass with zero failures and zero offenses.
- `README.md`, `docs/api.md`, `docs/testing.md`, and `CHANGELOG.md` reflect the new public API.
