---
title: Sales Invoice Idempotency Key - Plan
type: feat
date: 2026-12-08
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Sales Invoice Idempotency Key - Plan

## Goal Capsule

- **Objective:** Host applications can safely retry sales invoice creation after network timeouts or crashes without creating duplicate invoices at Mollie or corrupting already-synced local invoice records.
- **Means:** Add an optional `idempotency_key:` keyword argument to `MolliePay.create_sales_invoice` and `MolliePay::Billable#mollie_create_sales_invoice` (KTD1), validate non-nil keys and reject string-keyed `"idempotency_key"` passthrough before any HTTP call including customer creation (KTD2), and persist creation responses through an insert-only model path that refuses stale status regressions and cross-customer overwrites on idempotent replay (KTD3).
- **Authority:** Product Contract (`R1`-`R5`) governs behavior; Planning Contract (`KTD1`-`KTD4`) governs mechanism; `AGENTS.md` and `docs/solutions/` rules override convenience.
- **Execution profile:** Single PR on a fresh feature branch from `master` (closes `#181`), zero database migrations.
- **Stop conditions:** Stop if `bin/rails test` or `bin/rubocop` fails, if `idempotencyKey` leaks into the JSON request body, or if a replayed creation snapshot regresses an existing local `MolliePay::SalesInvoice` status or reassigns its customer.
- **Ship ownership:** `ce-work` implements and commits locally; `lfg` runs simplify, code review, compound, commit/push/PR, and pipeline CI babysit; merging stays with the user.

---

## Product Contract

### Summary

Allow callers of `MolliePay.create_sales_invoice` and `MolliePay::Billable#mollie_create_sales_invoice` to supply a deterministic `idempotency_key:` that is forwarded to Mollie as the `Idempotency-Key` HTTP header (never serialized into the JSON body), while preserving automatic `SecureRandom.uuid` generation when omitted or `nil`. Protect local persistence during `Billable#mollie_create_sales_invoice` retries so replayed Mollie creation responses converge onto the existing local invoice without regressing status, double-firing hooks, or crossing customer boundaries.

### Problem Frame

`MolliePay.create_sales_invoice` always generates a fresh `SecureRandom.uuid` for `Idempotency-Key`, and passing `idempotency_key:` in `**options` gets camelized into `idempotencyKey` in the JSON request body instead of the HTTP header. When a host app creates a paid sales invoice inside a retried hook such as `on_mollie_subscription_charged` and loses the response to a network timeout or process crash after Mollie accepts creation, retrying creates a duplicate invoice at Mollie. Even once Mollie deduplicates via a deterministic key, replaying Mollie's cached creation response through `SalesInvoice.record_from_mollie` could downgrade a local invoice already advanced by a webhook (because `SalesInvoice::ALLOWED_FROM` permits cyclic status transitions) or overwrite `customer_id` if a key collided across customers.

### Requirements

**Idempotency key API and validation**

- R1. `MolliePay.create_sales_invoice` and `MolliePay::Billable#mollie_create_sales_invoice` accept an optional `idempotency_key:` keyword argument (defaulting to `nil`) and send it to `POST /v2/sales-invoices` via the `Idempotency-Key` HTTP header, never inside the JSON request body.
- R2. When `idempotency_key:` is omitted or `nil`, a fresh `SecureRandom.uuid` is generated and sent in the `Idempotency-Key` header; when a non-`nil` value is provided that is not a non-blank `String` (for example `""`, `"   "`, `false`, or a non-String), `ArgumentError` is raised before any HTTP request is made.
- R3. Passing a string-keyed `"idempotency_key"` inside `**options` (including via a splatted `ActiveSupport::HashWithIndifferentAccess`) raises `ArgumentError` before any HTTP request is made instead of camelizing into `idempotencyKey` in the JSON body.

**Retry-safe persistence and verification**

- R4. `Billable#mollie_create_sales_invoice` persists newly created invoices and enqueues `on_mollie_sales_invoice_issued` / `on_mollie_sales_invoice_paid` once; when Mollie replays an existing invoice on retry, an already-persisted local `MolliePay::SalesInvoice` belonging to the same customer is returned unchanged without regressing its status or re-enqueuing hooks, and an invoice belonging to another customer raises `MolliePay::Error`.
- R5. Automated tests prove the HTTP header, absence of `idempotencyKey` in the JSON body, `RequestSignature` signing of caller-supplied keys, input validation (including customerless billables), and retry persistence via WebMock and model tests; `lib/mollie_pay.rb`, `README.md`, and `CHANGELOG.md` document `idempotency_key:` with tenant-scoped logical-operation key guidance (using an immutable operation/tenant identifier and snapshotted payload rather than hashing mutable fields, never forwarding unscoped end-user keys), Mollie's 1-hour idempotency window (noting `POST /v2/sales-invoices` sends no `customerId` and the local `customer_id` check only runs after the first row commits), and `Mollie::RequestError` semantics (`400 Bad Request` on parameter/endpoint mismatch; `409 Conflict` on concurrent in-flight duplicates retryable with backoff, and observed on `/v2/sales-invoices` parameter mismatches after `422`).

### Acceptance Examples

- AE1. **Caller-supplied key reaches `Idempotency-Key` header only** (Covers R1, R5)
  - **Given:** A caller invokes `MolliePay.create_sales_invoice` or `org.mollie_create_sales_invoice` with `idempotency_key: "sub-inv-tr_123"`.
  - **When:** `POST https://api.mollie.com/v2/sales-invoices` is issued.
  - **Then:** The HTTP request carries `Idempotency-Key: sub-inv-tr_123`, the JSON body contains no `idempotencyKey` or `idempotency_key` field, and when `request_signing_key` is configured the signed payload includes `"sub-inv-tr_123"`.
- AE2. **Omitted or `nil` key generates a UUID; blank or string-keyed inputs fail fast** (Covers R2, R3)
  - **Given:** A caller omits `idempotency_key:` or passes `idempotency_key: nil`, OR passes `idempotency_key: ""`, `idempotency_key: "   "`, `idempotency_key: 123`, or `"idempotency_key" => "k"` in `**options`.
  - **When:** `MolliePay.create_sales_invoice` or `org.mollie_create_sales_invoice` is called.
  - **Then:** Omitted and `nil` calls send a generated UUIDv4 in `Idempotency-Key`, while blank, non-String, and string-keyed `"idempotency_key"` calls raise `ArgumentError` with zero outbound HTTP requests.
- AE3. **Idempotent replay on `Billable#mollie_create_sales_invoice` is safe** (Covers R4)
  - **Given:** An invoice `invoice_retry1` was created with status `"issued"`, saved locally for `@org`, and later moved to `"paid"` by a webhook, OR was already saved for another customer.
  - **When:** `@org.mollie_create_sales_invoice(..., idempotency_key: "sub-inv-1")` runs again and Mollie replays the cached `"issued"` response for `invoice_retry1`.
  - **Then:** For the same customer, the existing `"paid"` local record is returned untouched with no status regression and zero new `NotifyBillableJob` enqueues; for another customer, `MolliePay::Error` is raised and the original row's `customer_id` is unchanged.

### Scope Boundaries

- **In scope:** `MolliePay.create_sales_invoice`, `MolliePay::Billable#mollie_create_sales_invoice`, creation-time local persistence on `MolliePay::SalesInvoice`, WebMock and model tests, and concise docs (`lib/mollie_pay.rb`, `README.md`, `CHANGELOG.md`).
- **Considered and not built:**
  - Wrapping Mollie `409 Conflict` / `400 Bad Request` idempotency errors in a custom `MolliePay::Error` subclass: omitted because every other MolliePay endpoint propagates `Mollie::RequestError` unchanged; reconsider only if hosts need engine-level retry classification.
  - Automatic follow-up `GET /v2/sales-invoices/:id` refresh when a replayed creation response still reports `"issuing"` after a previously discarded webhook: omitted because `mollie-api-ruby` does not expose Mollie's `Idempotent-Replayed` response header, so fresh `"issuing"` creations cannot be distinguished from replays without adding an extra `GET` on every caller-keyed creation (breaking callers/stubs expecting a single `POST`); reconsider if the SDK exposes replay headers or hosts report stuck `"issuing"` retries in practice.

### Deferred to Follow-Up Work

- Adding optional `idempotency_key:` support to sibling `Billable` POST operations (`mollie_pay_once`, `mollie_pay_first`, `mollie_subscribe`, `mollie_refund`, `mollie_create_mandate`, `mollie_capture`, `mollie_release_authorization`).
- Consolidating `:api_key` / `:api_endpoint` rejection across pre-existing `**options` pass-through wrappers (`create_sales_invoice`, `update_sales_invoice`, `payment_methods`, `sales_invoices`), already noted in `docs/solutions/integration-issues/mollie-options-passthrough-string-key-bypass.md`.

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Default `idempotency_key: nil` on both `MolliePay.create_sales_invoice` and `Billable#mollie_create_sales_invoice`, resolving `nil` to `SecureRandom.uuid` inside `MolliePay.create_sales_invoice`.** Chosen over `idempotency_key: SecureRandom.uuid` as the raw keyword default because `mollie-api-ruby`'s `Mollie::Client#perform_http_call` skips setting `Idempotency-Key` whenever `idempotency_key` is falsy; defaulting to `nil` and falling back inside `MolliePay.create_sales_invoice` matches every other optional keyword on `Billable` (`recipient: nil`, `mandate: nil`) and guarantees callers passing `idempotency_key: maybe_nil` never drop idempotency protection (governs R1, R2).
- KTD2. **Validate `idempotency_key` and reject string-keyed `"idempotency_key"` via a shared module helper `MolliePay.resolve_idempotency_key(idempotency_key, options)` called by both `MolliePay.create_sales_invoice` and the top of `Billable#mollie_create_sales_invoice` before `mollie_customer!`.** Mirrors `MolliePay.amount_within_precision?` in `lib/mollie_pay.rb`: rejects non-`nil` keys that are not non-blank Strings (`!key.is_a?(String) || key.blank?`) and rejects `options.key?("idempotency_key")` with `ArgumentError` without calling `to_sym` on untrusted keys, guaranteeing zero outbound HTTP requests (including `POST /v2/customers` for a customerless billable) and closing the Ruby 4.0.10 string-key / `HashWithIndifferentAccess` splat bypass documented in `docs/solutions/integration-issues/mollie-options-passthrough-string-key-bypass.md` (governs R2, R3).
- KTD3. **Add `MolliePay::SalesInvoice.record_created_from_mollie(mollie_si, customer)` backed by `save_new_mollie_record` for `Billable#mollie_create_sales_invoice`, leaving `SalesInvoice.record_from_mollie` untouched for live webhook syncs.** Creation responses from Mollie can be cached snapshots replayed within the 1-hour idempotency window rather than current live state. Using `save_new_mollie_record` mirrors `Billable#persist_created_mollie_payment`: an `:inserted` row enqueues `on_mollie_sales_invoice_issued` / `on_mollie_sales_invoice_paid` once, while a `:conflict` row verifies `saved_invoice.customer_id == customer.id` (raising `MolliePay::Error` on mismatch) and returns the existing record without running cyclic `ALLOWED_FROM` updates or re-firing hooks (governs R4).
- KTD4. **Keep `MolliePay::RequestSignature` unchanged and prove compatibility with an integration test.** `RequestSignature.payload` already signs `request["Idempotency-Key"].to_s` from the outbound `Net::HTTP` request built by `Mollie::Client`, so a caller-supplied key is automatically included in `X-Client-Signature` (governs R1, R5).

### High-Level Technical Design

```mermaid
flowchart TB
  A["Billable#mollie_create_sales_invoice(..., idempotency_key: nil)"] --> V["MolliePay.resolve_idempotency_key (before mollie_customer!)"]
  V -->|"invalid / string key"| E1["raise ArgumentError (no HTTP, no customer created)"]
  V -->|valid key or UUID| M["mollie_customer! -> MolliePay.create_sales_invoice"]
  D0["MolliePay.create_sales_invoice(..., idempotency_key: nil)"] --> V2["MolliePay.resolve_idempotency_key"]
  V2 -->|"invalid / string key"| E2["raise ArgumentError (no HTTP)"]
  V2 -->|valid key or UUID| H["POST /v2/sales-invoices + Idempotency-Key header"]
  M --> H
  H --> I["SalesInvoice.record_created_from_mollie"]
  I -->|inserted| J["Enqueue hook if issued/paid; return invoice"]
  I -->|"conflict: same customer"| K["Return existing local invoice unchanged"]
  I -->|"conflict: other customer"| E3["raise MolliePay::Error"]
```

### Assumptions

- Pipeline-mode default assumptions recorded for non-interactive execution:
  - Passing `idempotency_key: nil` falls back to `SecureRandom.uuid`, while non-`nil` blank or non-String values raise `ArgumentError` (KTD1, KTD2).
  - String-keyed `"idempotency_key"` in `**options` raises `ArgumentError` rather than being silently promoted or camelized into the body (KTD2).
  - `Mollie::RequestError` propagates unchanged (`400 Bad Request` on parameter/endpoint mismatch; `409 Conflict` on concurrent in-flight duplicates and observed on `/v2/sales-invoices` parameter mismatches after `422`).
  - Scope stays strictly on sales invoice creation (`MolliePay.create_sales_invoice` and `Billable#mollie_create_sales_invoice`), not sibling POST endpoints.

### Implementation Constraints

- Follow `AGENTS.md`: no service objects, Minitest + fixtures only, no new runtime gem dependencies, headless engine, RuboCop clean (`rubocop-rails-omakase`).
- Keep `MolliePay::SalesInvoice` method ordering aligned with `AGENTS.md` (constants -> associations -> validations -> scopes -> class methods -> public instance methods -> private).
- Pin HTTP assertions with WebMock against `POST https://api.mollie.com/v2/sales-invoices` per `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`, rather than relying only on `Mollie::SalesInvoice.stub(:create, ...)`.

### Sources / Research

- GitHub issue `#181` (`feat: Allow caller-supplied idempotency_key in create_sales_invoice`).
- `lib/mollie_pay.rb` (`create_sales_invoice`, `list_options`, `deep_camelize_keys`).
- `app/models/mollie_pay/billable.rb` (`mollie_create_sales_invoice`, `persist_created_mollie_payment`, `verify_sales_invoice_ownership!`).
- `app/models/mollie_pay/sales_invoice.rb` (`record_from_mollie`, `ALLOWED_FROM`, `notify_billable`) and `app/models/concerns/mollie_pay/syncable.rb`.
- `lib/mollie_pay/request_signature.rb` (`RequestSignature.payload` signing `request["Idempotency-Key"]`).
- `mollie-api-ruby 4.19.1` `lib/mollie/client.rb` (`perform_http_call` popping `:idempotency_key` and conditionally setting `request['Idempotency-Key']`).
- `docs/solutions/integration-issues/mollie-options-passthrough-string-key-bypass.md` (Ruby 4.0.10 string-key / `HashWithIndifferentAccess` splat behavior).
- `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md` (WebMock URL-pinning requirement).
- Mollie OpenAPI specification (`mollie/openapi/specs.yaml` `components.parameters.idempotency-key`) and Mollie API Idempotency documentation.

---

## Implementation Units

### U1. Support caller-supplied `idempotency_key:` on `MolliePay.create_sales_invoice`

- **Goal:** Accept, validate, and forward optional `idempotency_key:` on `MolliePay.create_sales_invoice` so it travels in the `Idempotency-Key` header (never in the JSON body) and defaults to `SecureRandom.uuid` when omitted or `nil`.
- **Requirements:** R1, R2, R3, R5
- **Dependencies:** None
- **Files:** `lib/mollie_pay.rb`, `test/lib/mollie_pay/sales_invoices_test.rb`
- **Approach:**
  1. Add `idempotency_key: nil` to `MolliePay.create_sales_invoice` and expose `MolliePay.resolve_idempotency_key(idempotency_key, options = {})` per KTD1 and KTD2 (rejecting string-keyed `"idempotency_key"` in `options` and any non-`nil` value that is not a non-blank `String` with `ArgumentError` before touching Mollie, and generating `SecureRandom.uuid` when `nil`).
  2. Forward the resolved key as `idempotency_key:` in `Mollie::SalesInvoice.create(params, idempotency_key: resolved_key)` so `deep_camelize_keys(options)` never serializes `idempotencyKey` into `params`.
  3. Update the doc comment on `MolliePay.create_sales_invoice` to cover `idempotency_key:` per R5 (tenant-scoped immutable logical-operation keys with snapshotted payloads, Mollie's 1-hour API-key-wide window with no `customerId` on `/v2/sales-invoices`, and `400` vs `409` `Mollie::RequestError` semantics).
  4. Add WebMock URL-pinned tests in `test/lib/mollie_pay/sales_invoices_test.rb` (this seam proves HTTP method/URL, `Idempotency-Key` header, JSON body shape, `RequestSignature` interaction, and zero HTTP requests on invalid keys; it does not hit live Mollie servers).
- **Execution note:** Implement test-first by writing the WebMock assertions before editing `lib/mollie_pay.rb`.
- **Patterns to follow:** `list_options` validation in `lib/mollie_pay.rb`; WebMock header/body tests in `test/lib/mollie_pay/request_signature_test.rb` and `test/lib/mollie_pay/list_operations_test.rb`.
- **Test scenarios:**
  - Covers AE1. Calling `MolliePay.create_sales_invoice(..., idempotency_key: "sub-inv-tr_123")` sends `POST /v2/sales-invoices` with header `Idempotency-Key: sub-inv-tr_123` and a JSON body containing neither `idempotencyKey` nor `idempotency_key`.
  - Covers AE1. With `request_signing_key` configured, `MolliePay.create_sales_invoice(..., idempotency_key: "sub-inv-tr_123")` produces a valid `X-Client-Signature` verified over a payload containing `"sub-inv-tr_123"` (per KTD4).
  - Covers AE2. Calling `MolliePay.create_sales_invoice` without `idempotency_key:` and with `idempotency_key: nil` both send a UUIDv4 `Idempotency-Key` header.
  - Covers AE2. Calling `MolliePay.create_sales_invoice` with `idempotency_key: ""`, `idempotency_key: "   "`, `idempotency_key: false`, or `idempotency_key: 123` raises `ArgumentError` and issues zero HTTP requests.
  - Covers AE2. Calling `MolliePay.create_sales_invoice` with `"idempotency_key" => "k"` or a splatted `ActiveSupport::HashWithIndifferentAccess` containing `"idempotency_key"` raises `ArgumentError` and issues zero HTTP requests.
- **Verification:** All tests in `test/lib/mollie_pay/sales_invoices_test.rb` pass with zero failures or errors.

### U2. Forward `idempotency_key:` in `Billable#mollie_create_sales_invoice` and guard replay persistence

- **Goal:** Expose `idempotency_key: nil` on `Billable#mollie_create_sales_invoice` and persist creation responses via an insert-only model path so idempotent retries never regress local status, duplicate hooks, or cross customer ownership.
- **Requirements:** R1, R2, R3, R4, R5
- **Dependencies:** U1
- **Files:** `app/models/mollie_pay/billable.rb`, `app/models/mollie_pay/sales_invoice.rb`, `test/models/mollie_pay/billable_test.rb`, `test/models/mollie_pay/sales_invoice_test.rb`
- **Approach:**
  1. Add `SalesInvoice.record_created_from_mollie(mollie_si, customer)` in `app/models/mollie_pay/sales_invoice.rb` per KTD3, sharing attribute construction with `record_from_mollie` via a private class helper so both methods stay in sync without duplication.
  2. On `:inserted`, enqueue `notify_billable` as `record_from_mollie` does and return the saved invoice; on `:conflict`, assert `saved_invoice.customer_id == customer.id` (raising `MolliePay::Error` if owned by another customer) and return `saved_invoice` unchanged without calling `sync_existing_record` or re-enqueuing hooks.
  3. Update `Billable#mollie_create_sales_invoice` to accept `idempotency_key: nil`, call `MolliePay.resolve_idempotency_key(idempotency_key, options)` at entry **before** `mollie_customer!` (so invalid keys fail fast with zero HTTP calls even for customerless billables, per KTD2), forward the resolved `idempotency_key:` to `MolliePay.create_sales_invoice`, and persist via `SalesInvoice.record_created_from_mollie(mollie_si, customer)`.
  4. Add WebMock end-to-end tests in `test/models/mollie_pay/billable_test.rb` and unit tests in `test/models/mollie_pay/sales_invoice_test.rb` (this seam proves `Billable` forwarding, HTTP header/body wire behavior, database insert/conflict convergence, ownership protection, and hook enqueueing; it does not hit live Mollie servers).
- **Execution note:** Implement test-first by writing the failing `SalesInvoice.record_created_from_mollie` and `Billable#mollie_create_sales_invoice` tests before updating the models.
- **Patterns to follow:** `Billable#persist_created_mollie_payment` (`Payment.save_new_mollie_record`), `Billable#verify_sales_invoice_ownership!`, and `SalesInvoice.record_from_mollie`.
- **Test scenarios:**
  - Covers AE1. Calling `@org.mollie_create_sales_invoice(..., idempotency_key: "sub-inv-tr_123")` through WebMock sends `POST /v2/sales-invoices` with `Idempotency-Key: sub-inv-tr_123`, omits `idempotencyKey` from the JSON body, and persists the local `MolliePay::SalesInvoice`.
  - Covers AE2. Calling `@org.mollie_create_sales_invoice` without `idempotency_key:` or with `idempotency_key: nil` sends a generated UUIDv4 `Idempotency-Key` header; passing `idempotency_key: ""`, `idempotency_key: "   "`, `idempotency_key: 123`, or string-keyed `"idempotency_key"` on a customerless `Organization` raises `ArgumentError` with zero outbound HTTP requests and zero `MolliePay::Customer` rows created.
  - Covers AE3. Calling `@org.mollie_create_sales_invoice` a second time when Mollie replays an `"issued"` response for an invoice that a webhook already moved to `"paid"` returns the existing `"paid"` local record untouched, preserves `paid_at`, and enqueues zero additional `NotifyBillableJob` jobs.
  - Covers AE3. Calling `SalesInvoice.record_created_from_mollie` when the local row already exists in `"payment-reversed"` and a replayed `"paid"` creation response arrives keeps status `"payment-reversed"` and enqueues zero hooks.
  - Covers AE3. Calling `SalesInvoice.record_created_from_mollie` (and `Billable#mollie_create_sales_invoice`) when Mollie replays an invoice `mollie_id` already belonging to another customer raises `MolliePay::Error` and leaves the existing row's `customer_id` unchanged.
  - Calling `SalesInvoice.record_created_from_mollie` after a simulated timeout before local insert (first local write) inserts the row and enqueues `on_mollie_sales_invoice_issued` / `on_mollie_sales_invoice_paid` once.
- **Verification:** All tests in `test/models/mollie_pay/billable_test.rb` and `test/models/mollie_pay/sales_invoice_test.rb` pass with zero failures or errors.

### U3. Update README and CHANGELOG documentation

- **Goal:** Document caller-supplied `idempotency_key:` usage and host payload-digest guidance in `README.md` and record the feature in `CHANGELOG.md`.
- **Requirements:** R5
- **Dependencies:** U1, U2
- **Files:** `README.md`, `CHANGELOG.md`
- **Approach:**
  1. Add a brief example and note under `### Sales Invoices (beta)` in `README.md` showing `idempotency_key:` on `mollie_create_sales_invoice` / `MolliePay.create_sales_invoice`, covering R5's key-scoping and error guidance: derive keys from an immutable tenant-scoped operation ID (such as billable/customer ID plus payment/order ID) rather than hashing mutable fields or forwarding raw end-user headers, pass stable snapshotted parameters (including explicit `recipient:` if billable attributes may change), note Mollie's 1-hour API-key-wide cache (and that `record_created_from_mollie`'s `customer_id` check catches cross-customer collisions only after the original row commits), and explain `400` (parameter/endpoint mismatch) vs `409` (concurrent in-flight duplicate retryable with backoff, and observed on `/v2/sales-invoices` mismatches after `422`).
  2. Add a bullet under `## [Unreleased]` -> `### Added` in `CHANGELOG.md`.
- **Patterns to follow:** Existing `### Sales Invoices (beta)` section in `README.md` and `## [Unreleased]` style in `CHANGELOG.md`.
- **Test scenarios:** Test expectation: none -- documentation-only unit; verified by full test suite and RuboCop remaining clean.
- **Verification:** Documentation accurately reflects the implemented signatures, validation behavior, and retry guidance; `bin/rails test` and `bin/rubocop` stay green.

---

## Verification Contract

| Check | Command | Required outcome |
|---|---|---|
| Sales invoice module & model tests | `bin/rails test test/lib/mollie_pay/sales_invoices_test.rb test/models/mollie_pay/sales_invoice_test.rb test/models/mollie_pay/billable_test.rb` | 0 failures, 0 errors, 0 skips |
| Full unit & integration suite | `bin/rails test` | 0 failures, 0 errors, 0 skips |
| Linter & style | `bin/rubocop` | 0 offenses |

---

## Definition of Done

- All three units (`U1`-`U3`) implemented and traced to `R1`-`R5` with no abandoned or experimental code left in the diff.
- All acceptance examples (`AE1`-`AE3`) proven by WebMock and model tests covering header forwarding, body exclusion, request signing, validation, and replay safety.
- `bin/rails test` and `bin/rubocop` pass with zero failures, errors, skips, or offenses.
- `lib/mollie_pay.rb`, `README.md`, and `CHANGELOG.md` accurately document `idempotency_key:` usage and retry constraints.
