---
title: Mollie List Operations - Plan
type: feat
date: 2026-12-04
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Mollie List Operations - Plan

## Goal Capsule

- **Objective:** Host applications can inspect and paginate account-wide Mollie payments, refunds, chargebacks, and subscriptions directly through `MolliePay` without dropping down to raw `mollie-api-ruby` classes.
- **Means:** Expose four thin module-level wrappers on `MolliePay` delegating to top-level `Mollie::*.all` with `nil` query options compacted and SDK client-override keys rejected before dispatch (KTD1–KTD2).
- **Authority:** Product Contract (`R1`–`R5`) governs behavior; Planning Contract (`KTD1`–`KTD3`) governs mechanism; `AGENTS.md` and `docs/solutions/` non-negotiables override convenience.
- **Execution profile:** Single PR on a fresh feature branch from `master` (closes `#81`), zero database migrations.
- **Stop conditions:** Stop if `bin/rails test` or `bin/rubocop` fails, if `test/lib/mollie_pay/sdk_resource_paths_test.rb` reports offenders, or if any WebMock test fails to pin the exact Mollie v2 list URL.
- **Ship ownership:** `ce-work` implements and commits locally; `lfg` runs simplify, code review, commit/push/PR, and pipeline CI babysit; merging stays with the user.

---

## Product Contract

### Summary

Add four global module-level list wrappers on `MolliePay` (`MolliePay.payments`, `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions`) that forward keyword query options to Mollie's v2 list endpoints and return `Mollie::List` objects directly, matching `MolliePay.sales_invoices` and `MolliePay.payment_methods`. Cover every endpoint with WebMock URL-pinned tests and document the new API in `docs/api.md`, `README.md`, and `CHANGELOG.md`.

### Problem Frame

Host applications using `mollie_pay` already have module-level live API helpers for payment methods (`MolliePay.payment_methods`) and sales invoices (`MolliePay.sales_invoices`), while normal per-customer queries use local ActiveRecord associations. When an admin tool or reconciliation task needs to list account-wide payments, refunds, chargebacks, or subscriptions directly from Mollie, developers currently have to bypass `MolliePay` and call raw `mollie-api-ruby` resource classes directly.

### Key Decisions

- **Global `MolliePay` module wrappers for all four resources** (session-settled: user-directed — chosen over omitting `subscriptions` or adding customer/payment-scoped wrappers on `Billable`/`Payment` or `customer:`/`payment:` keyword routing: matches `MolliePay.sales_invoices` and keeps `Billable` and models focused on local ActiveRecord queries). Governs R1, R2.
- **Direct read-only Mollie API pass-through without local persistence** (session-settled: user-approved — chosen over upserting or syncing returned items into local tables: list wrappers are convenience inspection/reconciliation reads and must not mutate local state). Governs R1, R3.
- **No new `TestHelper` method stubs** (session-settled: user-approved — chosen over adding `stub_mollie_*_list` helpers: matches `MolliePay.payment_methods` and `MolliePay.sales_invoices`, which expose no dedicated `TestHelper` stubs). Governs R4.

### Requirements

**List wrapper API**

- R1. `MolliePay` defines four module-level methods — `MolliePay.payments(**options)`, `MolliePay.refunds(**options)`, `MolliePay.chargebacks(**options)`, and `MolliePay.subscriptions(**options)` — each performing a read-only `GET` to Mollie's corresponding global list endpoint (`/v2/payments`, `/v2/refunds`, `/v2/chargebacks`, `/v2/subscriptions`) and returning the SDK's `Mollie::List` object without writing to or syncing local database records.
- R2. Every list method forwards keyword query parameters accepted by its Mollie endpoint (`from` and `limit` on all four; `sort` on payments, refunds, and chargebacks; `embed` on refunds and chargebacks; `profile_id` and `testmode` for organization-level credentials), omitting any keyword whose value is `nil` and rejecting SDK client-override keys (`api_endpoint`, `api_key`) with `ArgumentError` before issuing any HTTP request.
- R3. Returned `Mollie::List` objects preserve full Mollie pagination and SDK item typing (`Mollie::Payment`, `Mollie::Refund`, `Mollie::Chargeback`, `Mollie::Subscription`), and Mollie API errors propagate untouched.

**Verification and documentation**

- R4. Automated tests exercise all four methods through the full `mollie-api-ruby` HTTP pipeline using WebMock URL pinning (exact `/v2/{payments,refunds,chargebacks,subscriptions}` paths, camelCase HAL+JSON responses, per-endpoint valid query-parameter forwarding including `nil`-compacting and snake_case camelization, `ArgumentError` rejection of `api_endpoint:`/`api_key:` with zero HTTP requests, empty lists, `Mollie::List#next` pagination, and error propagation) while keeping `test/lib/mollie_pay/sdk_resource_paths_test.rb` green.
- R5. `docs/api.md`, `README.md`, and `CHANGELOG.md` document `MolliePay.payments`, `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions` as live, read-only, account-wide wrappers intended for authorized admin/reconciliation contexts (not tenant-facing views, which should use `Billable` associations), including per-endpoint query options, the organization-credential note for `profile_id:`/`testmode:`, strong-parameter allowlisting guidance, and safe `Mollie::List` cursor pagination (`page.links&.dig("next", "href").present?` plus the `#empty?`/`#blank?`/`#present?` caveat).

### Acceptance Examples

- AE1. **Global listing returns typed `Mollie::List` items** (Covers R1, R3)
  - **Given:** Mollie returns a HAL+JSON list response on `GET /v2/payments` (or `/v2/refunds`, `/v2/chargebacks`, `/v2/subscriptions`).
  - **When:** `MolliePay.payments` (or `.refunds`, `.chargebacks`, `.subscriptions`) is called with no arguments.
  - **Then:** A `Mollie::List` containing typed SDK items (`Mollie::Payment`, `Mollie::Refund`, `Mollie::Chargeback`, `Mollie::Subscription`) is returned and no local database rows are created or modified.
- AE2. **Query options forward cleanly, `nil` values are dropped, and SDK transport overrides are rejected** (Covers R2, R3)
  - **Given:** A caller passes valid endpoint options such as `limit: 25, from: nil, profile_id: "pfl_123", sort: "desc"` (or `embed: "payment"` on refunds/chargebacks), OR passes `api_endpoint:` / `api_key:`.
  - **When:** `MolliePay.payments(...)` (or the matching list method) is called.
  - **Then:** Valid calls hit the exact camelized URL with `nil` keys omitted (`GET /v2/payments?limit=25&profileId=pfl_123&sort=desc`), following `list.next` while `list.links&.dig("next", "href").present?` fetches the next page, and calls passing `api_endpoint:` or `api_key:` raise `ArgumentError` with zero outbound HTTP requests.
- AE3. **Empty list and HTTP error handling** (Covers R3, R4)
  - **Given:** Mollie returns `count: 0` with an empty `_embedded` array, OR returns HTTP `422`/`401`.
  - **When:** Any of the four list methods is called.
  - **Then:** An empty response returns an empty `Mollie::List` (`size == 0`, `list.next` makes no HTTP request), and HTTP errors propagate as `Mollie::RequestError`.

### Scope Boundaries

- **Out of scope:** Customer- and payment-scoped list wrappers (`GET /v2/customers/{id}/payments`, `GET /v2/payments/{id}/refunds`, `GET /v2/payments/{id}/chargebacks`) on `Billable`, models, or `MolliePay`.
- **Out of scope:** Persisting or reconciling returned list entries into local `mollie_pay_*` tables (reconciliation belongs to webhooks and `SyncSubscriptionsJob`).
- **Out of scope:** New `MolliePay::TestHelper` stub helpers (per Key Decisions).
- **Considered and not built:** Automatic multi-page iteration (`each_page` / eager fetch-all helper) — omitted because `Mollie::List#next` already handles cursor pagination on demand and an eager fetch-all risks unbounded API calls and rate limits; reconsider only if hosts request a bounded cursor enumerator.
- **Considered and not built:** Pre-validating Mollie query parameter names or bounds (`limit`, `sort`, `embed`) locally before calling Mollie — omitted because Mollie validates query parameters authoritatively and returns descriptive `422` errors, and mirroring API parameter bounds locally would drift from Mollie's spec (only SDK client-override keys `api_endpoint` and `api_key`, which `mollie-api-ruby` strips before hitting Mollie, are rejected locally per KTD2).

---

## Planning Contract

### Key Technical Decisions

- KTD1. **Delegate directly to top-level `Mollie::Payment.all`, `Mollie::Refund.all`, `Mollie::Chargeback.all`, and `Mollie::Subscription.all` in `lib/mollie_pay.rb`** (session-settled: user-directed — chosen over scoped `Mollie::Customer::Payment.all` / `Mollie::Payment::Refund.all` / `Mollie::Payment::Chargeback.all` wrappers or omitting `subscriptions`: mirrors `MolliePay.sales_invoices(**options)` and keeps `Billable` focused on local AR associations; governs R1). `Mollie::Base.resource_name` resolves these four top-level classes to `/v2/payments`, `/v2/refunds`, `/v2/chargebacks`, and `/v2/subscriptions`, which are valid global Mollie v2 endpoints and explicitly permitted by `test/lib/mollie_pay/sdk_resource_paths_test.rb`.
- KTD2. **Compact `nil` values and reject SDK client-override keys (`:api_endpoint`, `:api_key`) via a shared private class helper before calling `.all`.** Verified in `mollie-api-ruby 4.19.1` (`lib/mollie/client.rb:73-74,155-156`): (1) `Mollie::Client#perform_http_call` pops `:api_endpoint` and `:api_key` from the query hash before constructing the HTTP request, so forwarding unvetted symbolized controller params could redirect `Authorization: Bearer <MOLLIE_API_KEY>` and Ed25519 `X-Client-Signature` headers to an attacker-controlled host or spoof responses; rejecting `:api_endpoint` and `:api_key` with `ArgumentError` closes that SSRF/exfiltration vector without maintaining a brittle query allowlist; (2) `Mollie::Client#build_nested_query` serializes `{ from: nil, limit: 10 }` into `?from&limit=10`, so `options.compact` omits `nil` keys cleanly while letting `Mollie::Client` camelize snake_case keys and leaving caller-held hashes unmutated (governs R2).
- KTD3. **WebMock URL-pinned integration tests in a dedicated `test/lib/mollie_pay/list_operations_test.rb` file.** Mirrors `test/lib/mollie_pay/payment_methods_test.rb` and `test/lib/mollie_pay/sales_invoices_test.rb` while following `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md` by pinning every `GET https://api.mollie.com/v2/{payments,refunds,chargebacks,subscriptions}` URL via WebMock instead of method-level `.stub(:all, ...)` (which bypasses URL construction and query serialization). Uses existing camelCase JSON fixtures (`payment.json`, `refund.json`, `subscription.json`, and chargeback payload matching `payment_with_chargebacks.json`) wrapped in Mollie's HAL+JSON `_embedded` / `_links` list envelope (governs R4).

### Implementation Constraints

- Follow `AGENTS.md`: no service objects, Minitest + fixtures only, no new runtime gem dependencies, headless engine (no views/JS/CSS), RuboCop clean.
- Keep `test/lib/mollie_pay/sdk_resource_paths_test.rb` untouched and passing (never introduce top-level `get`/`create`/`update`/`delete`/`cancel` calls on `Mollie::Refund`, `Mollie::Chargeback`, or `Mollie::Subscription`).
- Note `Mollie::Base.request` calls `options.delete(self.parent_id)` (on top-level classes `:mollie_id`); Ruby's `**options` plus `.compact` guarantees a fresh Hash on every call so caller hashes are never mutated.

### Sources / Research

- GitHub issue `#81` (`feat: Add list operations for payments, refunds, and chargebacks`, verified against `mollie/openapi@29d3dc4`).
- `lib/mollie_pay.rb` (`payment_methods`, `sales_invoices` module wrapper pattern).
- `test/lib/mollie_pay/sdk_resource_paths_test.rb` (static guard allowing `.all` on top-level classes).
- `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md` (WebMock URL-pinning requirement and top-level `.all` validity).
- `docs/solutions/integration-issues/mollie-chargeback-model-api-discovery.md` (camelCase HAL+JSON fixture convention).
- `mollie-api-ruby 4.19.1` `lib/mollie/base.rb`, `lib/mollie/list.rb`, and `lib/mollie/client.rb:77-80,145-166` (`Util.camelize_keys`, `build_nested_query` nil handling, `Mollie::List#next`).

---

## Implementation Units

### U1. Module-level list wrappers and WebMock tests

- **Goal:** Expose `MolliePay.payments`, `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions` in `lib/mollie_pay.rb` and prove URL paths, query forwarding, pagination, and error handling via WebMock.
- **Requirements:** R1, R2, R3, R4
- **Dependencies:** None
- **Files:** `lib/mollie_pay.rb`, `test/lib/mollie_pay/list_operations_test.rb`
- **Approach:**
  1. Add `MolliePay.payments(**options)`, `MolliePay.refunds(**options)`, `MolliePay.chargebacks(**options)`, and `MolliePay.subscriptions(**options)` to `lib/mollie_pay.rb` alongside `payment_methods` and `sales_invoices`, each sanitizing options via a shared private class helper (`list_options(options)`) that rejects `:api_endpoint` and `:api_key` with `ArgumentError` and compacts `nil` values before calling the matching top-level SDK class's `.all(...)` per KTD1 and KTD2, with brief YARD-style doc comments matching the surrounding module methods.
  2. Add `test/lib/mollie_pay/list_operations_test.rb` exercising all four endpoints end-to-end through `mollie-api-ruby` and WebMock per KTD3 (this seam proves URL construction, query camelization, `nil` stripping, `api_endpoint:`/`api_key:` rejection, HAL+JSON parsing into `Mollie::List`, and pagination cursor follow-up; it does not hit live Mollie servers).
- **Execution note:** Implement test-first by writing the WebMock URL-pinned tests before adding the module methods.
- **Patterns to follow:** `MolliePay.sales_invoices` in `lib/mollie_pay.rb`; WebMock URL-pinning style in `test/models/mollie_pay/billable_test.rb` and `lib/mollie_pay/test_helper.rb` (`mollie_fixture`).
- **Test scenarios:**
  - Covers AE1. Calling each of `MolliePay.payments`, `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions` with no options hits `GET /v2/payments`, `GET /v2/refunds`, `GET /v2/chargebacks`, and `GET /v2/subscriptions`, returns a `Mollie::List` of `Mollie::Payment`, `Mollie::Refund`, `Mollie::Chargeback`, and `Mollie::Subscription` respectively with expected IDs, and leaves local database record counts unchanged.
  - Covers AE2. Calling each list method with valid per-endpoint options (`from:`, `limit:`, `sort:`, `profile_id:` on payments; `from:`, `limit:`, `sort:`, `embed: "payment"`, `profile_id:` on refunds and chargebacks; `from:`, `limit:`, `profile_id:` on subscriptions) sends the exact camelized query string, omits keys passed with `nil` values (e.g., `from: nil, limit: 10` requests `?limit=10` without `from`), and does not mutate a caller-held options hash.
  - Covers AE2. Passing `api_endpoint:` or `api_key:` (even with a `nil` value) to any of the four list methods raises `ArgumentError` with zero outbound HTTP requests.
  - Covers AE2. Following `list.next` on a paginated `Mollie::List` response (guarded by `list.links&.dig("next", "href").present?`) fetches the `_links.next.href` URL and returns the second page of typed SDK items.
  - Covers AE3. An empty HAL+JSON list response (`count: 0`, empty `_embedded` array, `next: null`) returns a `Mollie::List` with `size == 0`, and calling `list.next` returns an empty `Mollie::List` without issuing another HTTP request.
  - Covers AE3. A Mollie `422` or `401` JSON error response propagates as `Mollie::RequestError`.
- **Verification:** All new tests in `test/lib/mollie_pay/list_operations_test.rb` and `test/lib/mollie_pay/sdk_resource_paths_test.rb` pass with zero failures or errors.

### U2. Documentation and changelog updates

- **Goal:** Document the four new module-level list wrappers in user-facing API docs, README, and changelog.
- **Requirements:** R5
- **Dependencies:** U1
- **Files:** `docs/api.md`, `README.md`, `CHANGELOG.md`
- **Approach:**
  1. Add a concise `## Listing resources` section to `docs/api.md` (adjacent to `## Fetching live Mollie data` / `## Payment methods`) showing `MolliePay.payments`, `MolliePay.refunds`, `MolliePay.chargebacks`, and `MolliePay.subscriptions`, per-endpoint query options (`from:` and `limit:` on all four; `sort:` on payments, refunds, and chargebacks only; `embed: "payment"` on refunds and chargebacks only; `profile_id:` and `testmode:` only for organization-level credentials, not profile-bound `test_*`/`live_*` API keys), safe cursor pagination guarded by `page.links&.dig("next", "href").present?` (with a note that `Mollie::List` lacks `#empty?` so `#blank?`/`#present?` do not reflect item count and calling `#next` twice past the final page raises `NoMethodError`), and noting that calls return account-wide records across all customers (admin/reconciliation use only, not tenant-facing views; allowlist controller params) and do not write to local tables.
  2. Add a brief listing snippet to `README.md` right after `### Payment methods` noting account-wide admin/reconciliation scope and pointing to `docs/api.md` for options and pagination.
  3. Add an entry under `## [Unreleased]` -> `### Added` in `CHANGELOG.md`.
- **Patterns to follow:** `## Payment methods` in `docs/api.md`; `### Payment methods` in `README.md`; `[Unreleased]` style in `CHANGELOG.md`.
- **Test scenarios:** Test expectation: none -- documentation-only unit; verified by full test suite and RuboCop remaining clean.
- **Verification:** Documentation accurately reflects the implemented method signatures and options; full test suite and linter remain green.

---

## Verification Contract

| Check | Command | Required outcome |
|---|---|---|
| Full unit & integration suite | `bin/rails test` | 0 failures, 0 errors, 0 skips |
| Nested SDK path guard | `bin/rails test test/lib/mollie_pay/sdk_resource_paths_test.rb` | 0 offenders |
| Linter & style | `bin/rubocop` | 0 offenses |

---

## Definition of Done

- Both units (`U1`–`U2`) implemented and traced to `R1`–`R5` with no dead-end or experimental code left in the diff.
- All three Acceptance Examples (`AE1`–`AE3`) proven by WebMock URL-pinned tests in `test/lib/mollie_pay/list_operations_test.rb`.
- `bin/rails test` and `bin/rubocop` pass with zero failures, errors, skips, or offenses.
- `docs/api.md`, `README.md`, and `CHANGELOG.md` reflect the new `MolliePay` list API.
