-- Payment system baseline schema for PostgreSQL 14+.
-- Money is stored as integer minor units; every money value carries a currency.

BEGIN;

CREATE SCHEMA IF NOT EXISTS payment;

CREATE OR REPLACE FUNCTION payment.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = clock_timestamp();
  RETURN NEW;
END;
$$;

CREATE TABLE payment.orders (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id             BIGINT NOT NULL,
  amount              BIGINT NOT NULL CHECK (amount > 0),
  currency            CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  status              TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending', 'paid', 'cancelled', 'expired')),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE payment.payments (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  order_id            BIGINT NOT NULL REFERENCES payment.orders(id),
  user_id             BIGINT NOT NULL,
  provider            TEXT NOT NULL,
  provider_payment_id TEXT,
  amount              BIGINT NOT NULL CHECK (amount > 0),
  currency            CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  status              TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending', 'processing', 'succeeded', 'failed', 'cancelled')),
  idempotency_key     TEXT NOT NULL,
  request_hash        TEXT NOT NULL,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (user_id, idempotency_key),
  UNIQUE (provider, provider_payment_id),
  CHECK (provider_payment_id IS NULL OR length(provider_payment_id) > 0)
);

CREATE UNIQUE INDEX payments_one_success_per_order
  ON payment.payments(order_id)
  WHERE status = 'succeeded';

CREATE TABLE payment.payment_attempts (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  payment_id          BIGINT NOT NULL REFERENCES payment.payments(id),
  attempt_number      INTEGER NOT NULL CHECK (attempt_number > 0),
  provider_reference  TEXT,
  status              TEXT NOT NULL
                      CHECK (status IN ('created', 'processing', 'succeeded', 'failed', 'unknown')),
  failure_code        TEXT,
  failure_message     TEXT,
  started_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  completed_at        TIMESTAMPTZ,
  UNIQUE (payment_id, attempt_number),
  CHECK (completed_at IS NULL OR completed_at >= started_at)
);

CREATE TABLE payment.refunds (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  payment_id          BIGINT NOT NULL REFERENCES payment.payments(id),
  provider_refund_id  TEXT,
  amount              BIGINT NOT NULL CHECK (amount > 0),
  currency            CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  status              TEXT NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending', 'processing', 'succeeded', 'failed')),
  idempotency_key     TEXT NOT NULL,
  request_hash        TEXT NOT NULL,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (payment_id, idempotency_key),
  UNIQUE (provider_refund_id),
  CHECK (provider_refund_id IS NULL OR length(provider_refund_id) > 0)
);

CREATE TABLE payment.accounts (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  owner_type          TEXT NOT NULL,
  owner_id            BIGINT NOT NULL,
  currency            CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (owner_type, owner_id, currency)
);

CREATE TABLE payment.account_balances (
  account_id          BIGINT PRIMARY KEY REFERENCES payment.accounts(id),
  balance             BIGINT NOT NULL DEFAULT 0,
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE payment.ledger_transactions (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  reference_type      TEXT NOT NULL,
  reference_id        BIGINT NOT NULL,
  status              TEXT NOT NULL DEFAULT 'posted'
                      CHECK (status IN ('pending', 'posted', 'reversed')),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (reference_type, reference_id)
);

CREATE TABLE payment.ledger_entries (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  transaction_id      BIGINT NOT NULL REFERENCES payment.ledger_transactions(id),
  account_id          BIGINT NOT NULL REFERENCES payment.accounts(id),
  amount              BIGINT NOT NULL CHECK (amount <> 0),
  created_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE payment.payment_webhook_events (
  id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  provider            TEXT NOT NULL,
  provider_event_id   TEXT NOT NULL,
  event_type          TEXT NOT NULL,
  payload             JSONB NOT NULL,
  received_at         TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  processed_at        TIMESTAMPTZ,
  processing_error    TEXT,
  UNIQUE (provider, provider_event_id)
);

CREATE INDEX payments_order_id_idx ON payment.payments(order_id);
CREATE INDEX payment_attempts_payment_id_idx ON payment.payment_attempts(payment_id);
CREATE INDEX refunds_payment_id_idx ON payment.refunds(payment_id);
CREATE INDEX ledger_entries_account_id_idx ON payment.ledger_entries(account_id);
CREATE INDEX webhook_events_unprocessed_idx
  ON payment.payment_webhook_events(received_at)
  WHERE processed_at IS NULL;

CREATE TRIGGER orders_set_updated_at
BEFORE UPDATE ON payment.orders
FOR EACH ROW EXECUTE FUNCTION payment.set_updated_at();

CREATE TRIGGER payments_set_updated_at
BEFORE UPDATE ON payment.payments
FOR EACH ROW EXECUTE FUNCTION payment.set_updated_at();

CREATE TRIGGER refunds_set_updated_at
BEFORE UPDATE ON payment.refunds
FOR EACH ROW EXECUTE FUNCTION payment.set_updated_at();

-- A refund is capped against succeeded refunds plus the refund being inserted.
-- The advisory transaction lock serializes refund checks for one payment.
CREATE OR REPLACE FUNCTION payment.enforce_refund_cap()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  paid_amount BIGINT;
  refunded_amount BIGINT;
  paid_currency CHAR(3);
BEGIN
  IF NEW.status NOT IN ('pending', 'processing', 'succeeded') THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(4711, NEW.payment_id);

  SELECT amount, currency INTO paid_amount, paid_currency
  FROM payment.payments
  WHERE id = NEW.payment_id AND status = 'succeeded';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'refund requires a succeeded payment: %', NEW.payment_id;
  END IF;

  IF NEW.currency <> paid_currency THEN
    RAISE EXCEPTION 'refund currency % does not match payment currency %', NEW.currency, paid_currency;
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO refunded_amount
  FROM payment.refunds
  WHERE payment_id = NEW.payment_id
    AND status IN ('pending', 'processing', 'succeeded')
    AND (TG_OP = 'INSERT' OR id <> NEW.id);

  IF refunded_amount + NEW.amount > paid_amount THEN
    RAISE EXCEPTION 'refund total (%) exceeds payment amount (%)', refunded_amount + NEW.amount, paid_amount;
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER refunds_enforce_cap
BEFORE INSERT OR UPDATE OF payment_id, amount, currency, status ON payment.refunds
FOR EACH ROW EXECUTE FUNCTION payment.enforce_refund_cap();

-- Posted ledger transactions must balance per currency. The application should
-- insert all entries in one transaction, then call this function before COMMIT.
CREATE OR REPLACE FUNCTION payment.assert_ledger_transaction_balanced(p_transaction_id BIGINT)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
  has_entries BOOLEAN;
  has_unbalanced_currency BOOLEAN;
BEGIN
  SELECT EXISTS (
    SELECT 1 FROM payment.ledger_entries
    WHERE transaction_id = p_transaction_id
  ) INTO has_entries;

  SELECT EXISTS (
    SELECT 1
    FROM payment.ledger_entries le
    JOIN payment.accounts a ON a.id = le.account_id
    WHERE le.transaction_id = p_transaction_id
    GROUP BY a.currency
    HAVING COUNT(*) < 2 OR SUM(le.amount) <> 0
  ) INTO has_unbalanced_currency;

  IF NOT has_entries OR has_unbalanced_currency THEN
    RAISE EXCEPTION 'ledger transaction % is not balanced', p_transaction_id;
  END IF;
END;
$$;

COMMIT;
