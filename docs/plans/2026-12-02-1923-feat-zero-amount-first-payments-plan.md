---
title: Allow Zero-Amount First Payments - Plan
type: feat
date: 2026-12-02
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Allow Zero-Amount First Payments - Plan

## Goal Capsule

- **Objective:** Host applications can establish credit card and PayPal mandates via Mollie without charging a non-zero activation amount, while one-off and recurring payments still reject zero and negative amounts locally before calling Mollie.
- **Means:** Relax `MolliePay::Payment` amount validation to allow zero specifically when `sequence_type` is `"first"` (KTD1) and keep Mollie responsible for per-method minimum enforcement (KTD2).
- **Authority:** Issue `#138` (`Allow a zero-amount first payment for creditcard and PayPal`) and repository conventions in `AGENTS.md` (money precision, Minitest/fixtures only, no extra dependencies).
- **Execution profile:** Single pull request on a dedicated feature branch off `master`; no database migration required.
- **Stop conditions:** Any test failure or RuboCop offense on `master` behavior, or any unintended relaxation of amount validation on `oneoff`, `recurring`, `Refund`, `Subscription`, `SalesInvoice`, or `Chargeback`.
- **Completion:** Full `ce-work` implementation, verification, review, and PR shipping via LFG.

## Product Contract

### Summary

Change `MolliePay::Payment` amount validation so a payment with `sequence_type == "first"` accepts `0` (`BigDecimal("0")`) while still rejecting negative amounts, excessive decimal precision, and zero amounts on `oneoff` and `recurring` payments. Update the tutorial's mandate method table to note that PayPal also supports zero-amount first payments, and record the change in `CHANGELOG.md`.

### Problem Frame

`MolliePay::Payment` currently validates `amount` with unconditional `numericality: { greater_than: 0 }`, causing `Billable#mollie_pay_first(amount: BigDecimal("0"), ...)` and incoming webhooks for zero-amount first payments to fail local validation before Mollie is called or before the payment is recorded. Mollie explicitly supports zero-amount first payments for credit card and PayPal mandates, and `docs/tutorial.md` already documents that credit card mandates support zero-amount first payments. As a result, host applications that only want a mandate are forced to charge at least a cent.

### Requirements

- R1. `MolliePay::Payment` accepts `amount == 0` (`BigDecimal("0")`, `0`, or `"0.00"` from Mollie) when `sequence_type == "first"` and rejects negative amounts (`amount < 0`) and invalid precision (more than 4 decimal places or exceeding `MolliePay::MAX_AMOUNT`).
- R2. `MolliePay::Payment` continues to reject `amount <= 0` when `sequence_type` is `"oneoff"`, `"recurring"`, blank, or any non-`"first"` value.
- R3. `Billable#mollie_pay_first` with `amount: BigDecimal("0")` (or `0`) passes upfront validation, sends `{ currency: <configured>, value: "0.00" }` (or `"0"` for zero-decimal currencies via `MolliePay.mollie_amount`) to `Mollie::Payment.create`, and persists the payment locally with `amount == BigDecimal("0")`.
- R4. `Payment.record_from_mollie` creates and updates zero-amount `first` payments from Mollie responses, transitions them to `"paid"`, records the mandate, and enqueues `:on_mollie_first_payment_paid`.
- R5. `docs/tutorial.md` notes zero-amount first payment support for both credit card and PayPal in its mandate-method table, and `CHANGELOG.md` documents the change under `[Unreleased]`.

### Scope Boundaries

- **In scope:** Conditional `amount` validation on `MolliePay::Payment`, unit and integration tests across `Payment`, `Billable`, and `MolliePay.mollie_amount`, and targeted doc/changelog updates (`docs/tutorial.md`, `CHANGELOG.md`).
- **Considered and not built:** Local per-method allowlisting (restricting `amount == 0` to `method: "creditcard"` / `"paypal"`). `MolliePay::Payment` stores no `method` column, `mollie_pay_first` commonly omits `method:` so Mollie's hosted checkout selects among eligible methods, and Mollie's API already enforces per-method minimums (returning `422` for unsupported methods such as iDEAL). Evidence that would change this call: if MolliePay later adds a local `method` column and decides to validate method-specific Mollie minimums client-side.
- **Considered and not built:** Changing amount validation on `Refund`, `Subscription`, `SalesInvoice`, or `Chargeback`. None of those resources support zero-amount records in Mollie's API.

## Planning Contract

### Key Technical Decisions

- KTD1. **Split `Payment` numericality validation by `first_payment?`.** Keep `presence: true` and `amount_within_precision` unconditional on `MolliePay::Payment`, apply `numericality: { greater_than_or_equal_to: 0 }` when `first_payment?` is true, and keep `numericality: { greater_than: 0 }` when `first_payment?` is false. This reuses the existing `first_payment?` predicate (`sequence_type == "first"`), avoids changing any schema columns (`mollie_pay_payments.amount` is already `decimal(15,4)` defaulting to `"0.0"`), and keeps negative, blank, and non-`"first"` zero amounts rejected.
- KTD2. **Do not validate payment method locally for zero-amount first payments.** Let Mollie's Create Payment API remain the authority on which enabled payment methods accept `"0.00"` (creditcard, PayPal, or any future method Mollie enables), matching how the engine handles all other method-specific amount limits.

### Sources and Research

- Issue `#138`: https://github.com/peterberkenbosch/mollie_pay/issues/138
- Payment model validation and predicates: `app/models/mollie_pay/payment.rb` (`validates :amount`, `first_payment?`, `record_from_mollie`)
- Payment creation and upfront validation: `app/models/mollie_pay/billable.rb` (`mollie_pay_first`, `create_mollie_payment`)
- Money wire formatting and precision guard: `lib/mollie_pay.rb` (`mollie_amount`, `amount_within_precision?`) and `app/models/mollie_pay/application_record.rb` (`amount_within_precision`)
- Existing schema: `test/dummy/db/schema.rb` (`mollie_pay_payments.amount` is `decimal(15,4)`)
- Tutorial mandate table: `docs/tutorial.md` (Part 3: Subscriptions)

## Implementation Units

### U1. Allow zero amount on first payments in Payment validation and cover model/Billable/wire paths

- **Goal:** Permit `amount == 0` on `MolliePay::Payment` when `sequence_type == "first"` while preserving all other amount guards, and verify formatting, creation, and webhook sync paths end to end.
- **Requirements:** R1, R2, R3, R4
- **Dependencies:** None
- **Files:**
  - `app/models/mollie_pay/payment.rb`
  - `test/models/mollie_pay/payment_test.rb` (catches model validation and `record_from_mollie` sync semantics; misses `Billable` API payload construction)
  - `test/models/mollie_pay/billable_test.rb` (catches `mollie_pay_first` and `mollie_pay_once` upfront validation and `Mollie::Payment.create` wire payload; misses webhook sync)
  - `test/lib/mollie_pay/mollie_amount_test.rb` (catches `0` wire formatting for two-decimal and zero-decimal currencies)
- **Approach:**
  1. Replace the single `validates :amount` numericality rule in `app/models/mollie_pay/payment.rb` per KTD1, keeping `presence: true` and `validate :amount_within_precision`.
  2. Add unit and integration tests across `PaymentTest`, `BillableTest`, and `MollieAmountTest` exercising creation, webhook sync, and negative/non-first rejections.
- **Patterns to follow:** Existing `Payment` validation declarations and `test/models/mollie_pay/billable_test.rb` `mollie_pay_once rejects an invalid amount before calling Mollie` test pattern (stubbing `Mollie::Payment.create` to flunk if called).
- **Test scenarios:**
  - Happy path: `Payment` with `sequence_type: "first"` and `amount: BigDecimal("0")` is valid and persists as `BigDecimal("0")`.
  - Happy path: `Billable#mollie_pay_first(amount: BigDecimal("0"), ...)` sends `amount: { currency: "EUR", value: "0.00" }` and `sequenceType: "first"` to `Mollie::Payment.create` and returns a persisted `Payment` with `amount == BigDecimal("0")`.
  - Happy path: `MolliePay.mollie_amount(BigDecimal("0"))` returns `{ currency: "EUR", value: "0.00" }` and `MolliePay.mollie_amount(BigDecimal("0"), currency: "JPY")` returns `{ currency: "JPY", value: "0" }`.
  - Integration: `Payment.record_from_mollie` creates and updates a zero-amount `first` payment (`open -> paid`), triggers `Mandate.record_from_mollie_payment`, and enqueues `:on_mollie_first_payment_paid`.
  - Edge case: `Payment` with `sequence_type: "first"` rejects negative amounts (`BigDecimal("-0.01")`) and excessive precision (`BigDecimal("0.00001")`); `Billable#mollie_pay_first(amount: BigDecimal("-1"), ...)` raises `ActiveRecord::RecordInvalid` before calling `Mollie::Payment.create`.
  - Error path: `Payment` with `sequence_type: "oneoff"`, `"recurring"`, or `nil` still rejects `amount: BigDecimal("0")`; `Payment.record_from_mollie` still raises `ActiveRecord::RecordInvalid` for zero-amount `oneoff` and `recurring` payments.
- **Verification:** All new and existing tests in `PaymentTest`, `BillableTest`, and `MollieAmountTest` pass with zero failures or skips.

### U2. Align tutorial mandate table and changelog

- **Goal:** Document PayPal alongside credit card as supporting zero-amount first payments in the tutorial and add an `[Unreleased]` changelog entry.
- **Requirements:** R5
- **Dependencies:** U1
- **Files:**
  - `docs/tutorial.md`
  - `CHANGELOG.md`
- **Approach:**
  1. Update the PayPal row in Part 3's mandate-method table in `docs/tutorial.md` to mention zero-amount first payment support, matching the credit card row.
  2. Add a concise entry under `## [Unreleased]` in `CHANGELOG.md` explaining that `mollie_pay_first` and `MolliePay::Payment` now accept zero-amount first payments (for credit card and PayPal mandates) while one-off and recurring payments still require a positive amount.
- **Patterns to follow:** Existing `[Unreleased]` bullet prose style in `CHANGELOG.md` and the credit card table cell wording in `docs/tutorial.md`.
- **Test scenarios:** Test expectation: none -- documentation and changelog text only.
- **Verification:** `docs/tutorial.md` and `CHANGELOG.md` read clearly and accurately match the implemented behavior.

## Verification Contract

| Gate | Command | Applies To | Expected Outcome |
| --- | --- | --- | --- |
| Full test suite | `bin/rails test` | U1, U2 | 0 failures, 0 errors, 0 skips |
| Lint / style | `bin/rubocop` | U1, U2 | 0 offenses across all inspected files |

## Definition of Done

- All requirements R1–R5 and units U1–U2 are implemented on a dedicated branch off `master` with clean, atomic commits.
- `bin/rails test` and `bin/rubocop` pass with zero failures, errors, skips, or offenses.
- No abandoned or experimental code remains in the working tree or diff.
- No database migrations, service objects, views, or new gem dependencies are introduced.
