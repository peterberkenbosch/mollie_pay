---
title: "String-keyed api_key and api_endpoint bypass symbol-only option guards on Mollie wrappers"
date: 2026-12-04
category: integration-issues
module: MolliePay
problem_type: security_issue
component: payments
symptoms:
  - "Passing string-keyed api_key or api_endpoint into MolliePay.payments(**options) bypassed ArgumentError"
  - "Combining a keyword argument with an ActiveSupport::HashWithIndifferentAccess splat leaked ?apiKey=<secret> in the outbound Mollie URL"
  - "Unguarded **options forwarding to mollie-api-ruby allows :api_endpoint to redirect the Authorization header to an attacker-controlled host"
root_cause: missing_validation
resolution_type: code_fix
severity: high
framework_version: "ruby 4.0.10, mollie-api-ruby 4.19.1"
tags:
  - mollie-api
  - sdk-compatibility
  - keyword-arguments
  - ssrf
  - secrets-exposure
  - hash-with-indifferent-access
  - webmock
---

# String-keyed api_key and api_endpoint bypass symbol-only option guards on Mollie wrappers

## Problem

When `MolliePay` wraps a `mollie-api-ruby` read endpoint with `**options` pass-through, forwarding caller options directly to the SDK lets `:api_endpoint` and `:api_key` override the HTTP target host and `Authorization` header. Adding a symbol-only guard (`options.key?(:api_key)`) still leaves a bypass on Ruby 4.0.10: string-keyed `"api_key"` and `"api_endpoint"` slip through `**options` (including when splatting a Rails `ActiveSupport::HashWithIndifferentAccess` alongside a keyword argument) and are serialized into the outbound URL query string as `?apiKey=` and `?apiEndpoint=`.

## Symptoms

- Before the fix, `MolliePay.payments("api_key" => "live_secret")` and `MolliePay.payments(limit: 25, **ActiveSupport::HashWithIndifferentAccess.new("api_key" => "live_secret"))` did not raise `ArgumentError` and issued `GET https://api.mollie.com/v2/payments?apiKey=live_secret` and `GET https://api.mollie.com/v2/payments?limit=25&apiKey=live_secret` instead.
- Passing symbol `:api_endpoint` through an unguarded `**options` wrapper redirects the SDK's `Authorization: Bearer <MOLLIE_API_KEY>` header (and `X-Client-Signature` when request signing is enabled) to an arbitrary HTTPS host.
- Tests that asserted only symbol-keyed `{ api_endpoint: ... }` and `{ api_key: ... }` passed while string-keyed and mixed `HashWithIndifferentAccess` calls succeeded silently.

## What Didn't Work

- **Relying on `**options` to enforce symbol keys:** Observed on Ruby 4.0.10, `def self.payments(**options)` accepts string keys without error, and combining any keyword argument with a splatted `ActiveSupport::HashWithIndifferentAccess` builds a plain `Hash` whose splatted entries keep string keys.
- **Checking `FORBIDDEN_LIST_OPTIONS.select { |key| options.key?(key) }` against symbols only:** Because `FORBIDDEN_LIST_OPTIONS` contained `%i[ api_endpoint api_key ]`, `options.key?(:api_key)` returned `false` on a plain `Hash` holding `"api_key"`.
- **Testing with symbol-only hashes:** Stubbing or asserting rejection only for `{ api_key: ... }` and `{ api_endpoint: ... }` masked the string-key bypass until code review caught it.

## Solution

Check both symbol and string forms of each forbidden option key in `MolliePay.list_options` (`lib/mollie_pay.rb`) without calling `to_sym` on untrusted caller keys, and compact `nil` values afterward so `Hash#compact` preserves boolean `false` values like `testmode: false`:

```ruby
# lib/mollie_pay.rb
FORBIDDEN_LIST_OPTIONS = %i[ api_endpoint api_key ].freeze
private_constant :FORBIDDEN_LIST_OPTIONS

# before: misses "api_key", "api_endpoint", and mixed keyword + HashWithIndifferentAccess splats
def self.list_options(options)
  forbidden = FORBIDDEN_LIST_OPTIONS.select { |key| options.key?(key) }
  if forbidden.any?
    raise ArgumentError, "Unsupported list option(s): #{forbidden.join(", ")}"
  else
    options.compact
  end
end

# after: blocks both symbol and string forms before any HTTP request is issued
def self.list_options(options)
  forbidden = FORBIDDEN_LIST_OPTIONS.select { |key| options.key?(key) || options.key?(key.to_s) }
  if forbidden.any?
    raise ArgumentError, "Unsupported list option(s): #{forbidden.join(", ")}"
  else
    options.compact
  end
end
```

Cover symbol keys, string keys, `nil`-valued forbidden keys, and mixed keyword + `ActiveSupport::HashWithIndifferentAccess` splats with WebMock assertions verifying zero outbound HTTP requests (`test/lib/mollie_pay/list_operations_test.rb`, on branch `feat/list-operations` for issue #81, unmerged as of this writing).

## Why This Works

Two behaviors interact at the boundary between Ruby and `mollie-api-ruby`:

1. **SDK transport overrides (`mollie-api-ruby` `Mollie::Client#perform_http_call`):** Before building the request URL, the client pops symbol keys with `http_body.delete(:api_key) || query.delete(:api_key) || @api_key` and `http_body.delete(:api_endpoint) || query.delete(:api_endpoint) || @api_endpoint`, then opens an HTTPS connection to `URI.parse(api_endpoint)` with `Authorization: Bearer #{api_key}`. Any unguarded symbol `:api_endpoint` or `:api_key` in `options` overrides transport security directly.
2. **String-key leakage (`Mollie::Util.camelize_keys` + `Mollie::Client#build_nested_query`):** When `options` is a plain `Hash` containing string `"api_key"` or `"api_endpoint"`, `query.delete(:api_key)` does not pop it. Instead, `Mollie::Util.camelize_keys` converts every remaining key via `term.to_s` (`"api_key"` -> `"apiKey"`), and `build_nested_query` appends it to the request URL query string (`?apiKey=<secret>`), exposing credentials to proxies, APM traces, and access logs. Also, `build_nested_query` serializes `nil` values as bare keys (`?from`), which is why `options.compact` is required while preserving `false`.

Checking `options.key?(key) || options.key?(key.to_s)` against the small constant list `FORBIDDEN_LIST_OPTIONS` rejects both forms in `O(1)` without interning arbitrary caller keys or mutating the caller's hash.

## Prevention

- Route every new `**options` pass-through wrapper on `MolliePay` (such as planned wrappers in issue #54) through a shared option sanitizer that rejects both symbol and string forms of `:api_endpoint` and `:api_key` and calls `options.compact` (never `compact_blank`, which drops `testmode: false`).
- **Consolidation follow-up (one owner, one way):** Pre-existing sibling wrappers in `lib/mollie_pay.rb` — `MolliePay.payment_methods`, `MolliePay.payment_method`, and `MolliePay.sales_invoices` — still forward `options` directly to `Mollie::Method` and `Mollie::SalesInvoice` without `list_options`. Consolidating all read-only pass-through wrappers onto one shared option guard eliminates that remaining SSRF and credential-override surface.
- In WebMock tests for any `**options` wrapper, test all three call shapes against `assert_raises(ArgumentError)` plus `assert_not_requested :any, %r{\Ahttps?://}`:
  - symbol keys (`api_key: "..."`, `api_endpoint: "..."`, and `nil` values)
  - string keys (`"api_key" => "..."`, `"api_endpoint" => "..."`)
  - mixed keyword + `ActiveSupport::HashWithIndifferentAccess` splat (`wrapper(limit: 10, **ActiveSupport::HashWithIndifferentAccess.new("api_key" => "..."))`)

## Related Issues

- GitHub issue #81 (`MolliePay.payments`, `.refunds`, `.chargebacks`, `.subscriptions` list wrappers)
- GitHub issue #54 (planned read-only API wrappers that will also forward `**options`)
- GitHub issue #55 (Mollie Connect / OAuth multi-tenant credential scoping)
- `docs/solutions/integration-issues/mollie-sdk-top-level-classes-build-missing-endpoints.md`: why every new Mollie SDK call should be pinned with WebMock on the exact URL instead of method stubs.
