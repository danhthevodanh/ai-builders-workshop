# Payment database baseline

`payment_schema.sql` is a PostgreSQL baseline for the procedure in the supplied design. It deliberately keeps business state (`payments.status`) separate from financial history (`ledger_entries`).

## Included

- Orders, payments, payment attempts, refunds
- Scoped idempotency keys plus request hashes
- Provider payment/refund references and deduplicated webhook events
- Accounts, balance snapshots, and double-entry ledger tables
- Partial uniqueness for one successful payment per order
- Automatic `updated_at` timestamps
- Refund-cap trigger serialized with a per-payment advisory transaction lock
- Explicit ledger-balance assertion function

## Required transaction patterns

### Payment success

In one PostgreSQL transaction, lock the payment/order, update the payment to `succeeded`, insert the ledger transaction and at least two entries, call `payment.assert_ledger_transaction_balanced(...)`, update the account balance snapshot, and mark the order paid. The provider API call must happen outside this database transaction; provider retries are handled with the provider reference, idempotency key, webhook event, and reconciliation worker.

### Refund

Insert or update a refund inside a transaction. The trigger serializes concurrent refund checks for the same payment and counts `pending`, `processing`, and `succeeded` refunds toward the cap. A refund should only be marked `succeeded` after provider confirmation.

### Idempotency

Compute a canonical request hash in the API layer. On a repeated `(user_id, idempotency_key)`, return the existing payment only when the hash matches; otherwise reject the request as an idempotency-key reuse with a different payload.

## Important boundary

The ledger balance assertion is a function rather than a deferred constraint because PostgreSQL cannot express a cross-row aggregate constraint with a normal `CHECK`. Call it before committing every posted ledger transaction, or add a project-specific deferred constraint trigger if entries can be updated after insertion.

The schema intentionally does not store card numbers, CVV, or authentication secrets.
