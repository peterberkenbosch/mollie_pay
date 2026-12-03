# Webhooks

## Endpoint

Point your Mollie dashboard webhook URL to:

```
POST https://yourapp.com/mollie_pay/webhooks
```

## How it works

```
POST /mollie_pay/webhooks              (from Mollie)
  → validate mollie_id format           (reject junk IDs with 422)
  → ProcessWebhookJob.perform_later     (enqueue for async processing)
  → head :ok                            (respond immediately)

ProcessWebhookJob:
  → route by ID prefix (tr_ → Payment, sub_ → Subscription, re_ → Refund, stl_ → Settlement)
  → fetch full object from Mollie API
  → upsert local record via record_from_mollie
  → enqueue NotifyBillableJob for the on_mollie_* hook (only on actual state changes)
  → detect chargebacks via amount_charged_back comparison (see below)
```

No event model, no mutable state. The controller validates and enqueues. The job
fetches from Mollie and delegates to domain models. MolliePay responds immediately
with `200 OK`, then processes asynchronously via Active Job. On failure, the job
retries with polynomial backoff (up to 5 attempts). Resources not found on Mollie
(404) or locally (unknown subscription/refund IDs) are discarded, not retried.

## Authorized payments (pay later)

Manual-capture methods such as Billink move a payment to `authorized` before
`paid`. The webhook path above handles this without extra setup: the first
`authorized` webhook sets `authorized_at` and fires `on_mollie_payment_authorized`.
After `mollie_capture`, the next webhook moves the payment to `paid`; after
`mollie_release_authorization`, to `canceled` (or to `paid` when a capture had
already succeeded); and after 28 days without a capture, to `expired`. Each transition enqueues its hook (see Idempotency: hooks run at least once). Capture-level events
(`capture.succeeded`, `capture.failed`) exist only as next-gen webhook events and
are logged, not processed.

## Verification

No signature verification is needed. Mollie's webhook pattern sends only an
`id` parameter, which MolliePay validates against the format
`(tr|sub|re|stl)_[a-zA-Z0-9]+` and then fetches directly from the Mollie API.
The API key is the verification — only your key can fetch your objects.

## Chargeback detection

Mollie does **not** send separate chargeback webhooks. Chargebacks arrive via
the normal payment webhook (`tr_` prefix) — the payment status stays `"paid"`,
only `amountChargedBack` changes.

Detection works by comparing `amount_charged_back` before and after the payment
update in `Payment.record_from_mollie`. When the amount changes,
`MolliePay::SyncChargebacksJob` is enqueued to run `Chargeback.sync_for_payment`,
which fetches individual chargebacks from the Mollie API and upserts them
locally with independent retries.

```
Payment webhook or subscription sync (tr_xxx)
  → Payment.record_from_mollie
    → captures previous amount_charged_back
    → updates payment record
    → if amount_charged_back changed:
        → SyncChargebacksJob.perform_later(payment)
          → Chargeback.sync_for_payment(payment)
            → fetches chargebacks from Mollie API
            → upserts each chargeback (find_or_initialize_by mollie_id)
            → enqueues on_mollie_chargeback_received for new chargebacks
            → enqueues on_mollie_chargeback_reversed when reversed_at is set
```

Hooks are dispatched **after** all chargeback records are persisted, preventing
lost notifications on partial failure.

## Idempotency

Hooks fire **only on actual state changes**. For most models this means status
transitions. For chargebacks, it means new records (`new_record?` before save)
or newly reversed chargebacks (`reversed_at` changing from nil to a value).

If Mollie sends the same webhook multiple times (which it does routinely), or
two webhook workers finish out of order, local statuses never move backwards and
hooks do not re-trigger. Each synced model enforces allowed status transitions
and write-once timestamps in a single conditional SQL `UPDATE` with no database
lock held across Mollie API calls. For models with reversible transitions or
mutable fields (`Payment`, `Subscription`, and `SalesInvoice`), webhook jobs
check `sync_version` before fetching from Mollie and re-fetch if another writer
updated the row while the request was in flight.

Each hook runs in its own `MolliePay::NotifyBillableJob`, enqueued after the
record is saved. When your hook raises, for example because `mollie_subscribe`
hits a Mollie error, that job retries the hook with polynomial backoff, up to
5 attempts. Hooks are therefore at least once: implement your `on_mollie_*`
callbacks **idempotently**. They are safe for side effects (send emails,
provision access, update billing state) but must handle being called more than
once for the same transition.

Transition timestamps (`paid_at`, `canceled_at`, `failed_at`, `expired_at`,
`refunded_at`, `mandated_at`) and `Payment#created_at_mollie` are set once when
first observed and never overwritten.

## Active Job

MolliePay requires Active Job for webhook processing. Configure your queue
adapter in `config/application.rb`:

```ruby
config.active_job.queue_adapter = :solid_queue # or :sidekiq, :good_job, etc.
```

Webhook jobs are enqueued on the `:default` queue. Processing includes:

- **Retry policy:** polynomial backoff, up to 5 attempts on Mollie API and database errors
- **Discard policy:** Mollie 404s and locally unknown subscription/refund IDs are discarded immediately, as are next-gen sales invoice events for an invoice with no local record
- **Idempotency:** `record_from_mollie` uses `find_or_initialize_by` — safe to process the same webhook multiple times
- **Hooks:** each `on_mollie_*` hook runs in `NotifyBillableJob` on the `:default` queue, with its own retries (polynomial backoff, up to 5 attempts)
- **Chargebacks:** when `amount_charged_back` changes on a synced payment, `SyncChargebacksJob` reconciles the payment's chargebacks on the `:default` queue with independent retries (polynomial backoff, up to 5 attempts) and discards Mollie 404s or deleted payments
- **Pending mandates:** when a first payment is paid while its mandate is still `pending`, `RefreshPendingMandateJob` re-fetches the mandate with polynomial backoff, for up to 10 attempts over roughly four hours, until Mollie reports it `valid` or `invalid`
- **Customer cleanup:** when two calls create an owner's customer at the same time, the call that saves second enqueues `DeleteMollieCustomerJob` to delete the extra customer it created at Mollie, retrying with polynomial backoff (up to 5 attempts) and discarding Mollie 404s
- **Scheduled subscription sync:** Mollie sends no webhooks for subscription status changes (`canceled`, `suspended`, `completed`). Schedule `SyncSubscriptionsJob` to walk `pending` and `active` subscriptions and fan out one `SyncSubscriptionJob` per subscription on the sweep job's queue. Each `SyncSubscriptionJob` retries transient errors with polynomial backoff (up to 5 attempts), retries `StaleSyncError` (up to 2 job attempts after 3 uncached inline attempts), discards `ActiveJob::DeserializationError`, reconciles missed subscription payments before updating subscription status, and marks the subscription `canceled` locally (firing `on_mollie_subscription_canceled`) when Mollie answers `404` for the subscription itself

## Next-Gen Webhooks (beta)

MolliePay also supports Mollie's **Next-Gen Webhooks** — event-based webhook
subscriptions with HMAC-SHA256 signature verification. These are separate from
classic webhooks and provide event types not available via the classic approach
(e.g., `sales-invoice.paid`).

### Endpoint

```
POST https://yourapp.com/mollie_pay/webhook_events
```

Register this URL in the Mollie Dashboard under Webhooks. Select the event
types you want to receive.

### Configuration

```ruby
MolliePay.configure do |config|
  config.webhook_signing_secret = ENV["MOLLIE_WEBHOOK_SIGNING_SECRET"]
end
```

The signing secret is displayed once when you create the webhook subscription
in the Mollie Dashboard. Store it immediately — it cannot be retrieved later.

Without `webhook_signing_secret` the endpoint answers `404 Not Found` and
accepts no events, signed or not. An event the engine cannot verify is never
queued.

For secret rotation, pass an array:

```ruby
config.webhook_signing_secret = [
  ENV["MOLLIE_WEBHOOK_SECRET_NEW"],
  ENV["MOLLIE_WEBHOOK_SECRET_OLD"]
]
```

### How it works

```
POST /mollie_pay/webhook_events     (from Mollie, with X-Mollie-Signature header)
  → 404 if no signing secret is configured
  → verify HMAC-SHA256 signature
  → parse JSON event payload
  → 422 unless the body is an object with resource "event" and string
    id, type and entityId (any type is accepted, known or not)
  → ProcessWebhookEventJob.perform_later(event)
  → head :ok

ProcessWebhookEventJob#perform(event)
  → sales-invoice.* → find the local SalesInvoice by entityId
      → none: log and discard (the invoice was not created through the engine)
      → fetch the invoice from Mollie, SalesInvoice.record_from_mollie
      → on_mollie_sales_invoice_issued / _paid hooks fire only on a status change
  → any other type: log and ignore
  → on failure: retries with polynomial backoff (5 attempts), discards Mollie 404s
```

Subscribe the webhook to the `sales-invoice.*` events to keep local invoices in
sync. Payment and refund events are ignored: the engine syncs those through
classic webhooks, which Mollie still recommends for payment updates.

### Event payload

```json
{
  "resource": "event",
  "id": "whe_xxx",
  "type": "sales-invoice.paid",
  "entityId": "invoice_xxx",
  "createdAt": "2026-03-22T10:00:00+00:00",
  "_embedded": {
    "entity": { ... }
  }
}
```

### Classic vs Next-Gen coexistence

Both endpoints are active simultaneously:

| Endpoint | Payload | Verification | Events |
|----------|---------|-------------|--------|
| `POST /mollie_pay/webhooks` | Resource ID only | API key (implicit) | Payment and refund status changes (plus any `sub_` ID if sent) |
| `POST /mollie_pay/webhook_events` | Full event JSON | HMAC signature | Sales invoices (other event types are logged and ignored) |

Classic webhooks are **not** deprecated. The engine syncs payments and refunds
from classic webhooks; subscription status changes (which Mollie does not send
webhooks for) and any missed recurring payments are synced by scheduling
`MolliePay::SyncSubscriptionsJob`.

## Rate limiting

Both webhook endpoints are publicly accessible by design. Consider rate
limiting them at the infrastructure level:

```ruby
# config/initializers/rack_attack.rb
Rack::Attack.throttle("mollie_webhooks", limit: 100, period: 60) do |req|
  (req.path == "/mollie_pay/webhooks" || req.path == "/mollie_pay/webhook_events") && req.post? && req.ip
end
```
