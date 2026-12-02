-- Ledger core: append-only journal entries and double-entry postings.
--
-- Invariants enforced here (not by the application):
--   * every entry balances: SUM(CREDIT) = SUM(DEBIT) per entry_id (deferred check);
--   * postings and entries are append-only (UPDATE/DELETE are rejected by trigger);
--   * a posting uses the same currency as its account.
--
-- `transactions` is left untouched on purpose: it stays as the legacy write path
-- until the Go layer is ported to postings; drop it in a later migration.
-- `account.balance` also stays as a legacy projection; `account_balance` is the
-- derived source of truth and both must agree (reconcile with the query below).

ALTER TABLE account
    ADD COLUMN kind text NOT NULL DEFAULT 'USER' CHECK (kind IN ('USER', 'INTERNAL')),
    -- short stable code for internal accounts ("CASH", "SETTLEMENT"); NULL for users
    ADD COLUMN code text UNIQUE,
    ADD COLUMN currency char(3) NOT NULL DEFAULT 'BRL' CHECK (currency ~ '^[A-Z]{3}$');

-- Internal accounts have no CPF/e-mail.
ALTER TABLE account ALTER COLUMN user_cpf_cnpj DROP NOT NULL;
ALTER TABLE account ALTER COLUMN user_email DROP NOT NULL;

ALTER TABLE account
    ADD CONSTRAINT account_internal_requires_code
    CHECK (kind <> 'INTERNAL' OR code IS NOT NULL);

-- Internal accounts so money entering/leaving the platform always has a counter-leg.
-- CASH: deposits from and withdrawals to the outside world.
-- SETTLEMENT: money in transit while an external payment is being confirmed.
INSERT INTO account (id, user_name, password_hash, kind, code)
VALUES ('00000000-0000-0000-0000-000000000001', 'CAIXA', '!', 'INTERNAL', 'CASH'),
       ('00000000-0000-0000-0000-000000000002', 'LIQUIDACAO', '!', 'INTERNAL', 'SETTLEMENT')
ON CONFLICT DO NOTHING;

CREATE TABLE journal_entry (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- idempotency key supplied by the caller; replay must read this row, not re-apply
    external_id text NOT NULL,
    kind        text NOT NULL CHECK (kind IN ('TRANSFER', 'PIX', 'REFUND', 'DEPOSIT', 'WITHDRAWAL')),
    -- user or operator that caused the entry; NULL for system entries
    actor_id    uuid REFERENCES account(id),
    created_at  timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT journal_entry_external_id_key UNIQUE (external_id)
);

CREATE INDEX idx_journal_entry_created_at ON journal_entry (created_at DESC);

CREATE TABLE posting (
    -- global insert order; deterministic statement ordering (created_at has ties)
    seq        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entry_id   uuid NOT NULL REFERENCES journal_entry(id),
    account_id uuid NOT NULL REFERENCES account(id),
    direction  text NOT NULL CHECK (direction IN ('DEBIT', 'CREDIT')),
    amount     bigint NOT NULL CHECK (amount > 0),
    currency   char(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    -- one leg per account/direction per entry: replay cannot duplicate a leg
    CONSTRAINT posting_unique_leg UNIQUE (entry_id, account_id, direction)
);

CREATE INDEX idx_posting_account_seq ON posting (account_id, seq);
CREATE INDEX idx_posting_entry ON posting (entry_id);

CREATE FUNCTION ledger_forbid_mutation() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% is append-only: % is not allowed', TG_TABLE_NAME, TG_OP;
END;
$$;

CREATE TRIGGER posting_append_only
    BEFORE UPDATE OR DELETE ON posting
    FOR EACH ROW EXECUTE FUNCTION ledger_forbid_mutation();

CREATE TRIGGER journal_entry_append_only
    BEFORE UPDATE OR DELETE ON journal_entry
    FOR EACH ROW EXECUTE FUNCTION ledger_forbid_mutation();

CREATE FUNCTION ledger_assert_balanced() RETURNS trigger
    LANGUAGE plpgsql AS $$
DECLARE
    imbalance bigint;
BEGIN
    SELECT COALESCE(SUM(CASE direction WHEN 'CREDIT' THEN amount ELSE -amount END), 0)
      INTO imbalance
      FROM posting
     WHERE entry_id = NEW.entry_id;

    IF imbalance <> 0 THEN
        RAISE EXCEPTION 'journal entry % does not balance (off by %)', NEW.entry_id, imbalance;
    END IF;

    RETURN NULL;
END;
$$;

-- Deferred: legs are inserted one by one, so the sum is only meaningful at commit.
CREATE CONSTRAINT TRIGGER posting_balanced
    AFTER INSERT ON posting
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger_assert_balanced();

CREATE FUNCTION posting_assert_account_currency() RETURNS trigger
    LANGUAGE plpgsql AS $$
DECLARE
    account_currency char(3);
BEGIN
    SELECT currency INTO account_currency FROM account WHERE id = NEW.account_id;

    IF account_currency IS NULL THEN
        RAISE EXCEPTION 'account % not found', NEW.account_id;
    END IF;

    IF NEW.currency <> account_currency THEN
        RAISE EXCEPTION 'posting currency % does not match account % currency %',
            NEW.currency, NEW.account_id, account_currency;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER posting_currency_guard
    BEFORE INSERT ON posting
    FOR EACH ROW EXECUTE FUNCTION posting_assert_account_currency();

-- Derived balance: the ledger is the source of truth.
CREATE VIEW account_balance AS
SELECT a.id AS account_id,
       a.currency,
       COALESCE(SUM(CASE p.direction WHEN 'CREDIT' THEN p.amount ELSE -p.amount END), 0)::bigint AS amount
  FROM account a
  LEFT JOIN posting p ON p.account_id = a.id
 GROUP BY a.id, a.currency;

-- Passbook: one row per leg with the running balance at that point.
CREATE VIEW account_statement AS
SELECT p.account_id,
       p.seq,
       p.entry_id,
       e.kind,
       p.direction,
       p.amount,
       p.currency,
       e.created_at,
       SUM(CASE p.direction WHEN 'CREDIT' THEN p.amount ELSE -p.amount END)
           OVER (PARTITION BY p.account_id ORDER BY p.seq) AS running_balance
  FROM posting p
  JOIN journal_entry e ON e.id = p.entry_id;

-- Reconciliation (must return no rows):
--   SELECT * FROM account_balance b
--    WHERE b.amount <> (SELECT balance FROM account a WHERE a.id = b.account_id);
-- Global conservation (must always return 0):
--   SELECT COALESCE(SUM(CASE direction WHEN 'CREDIT' THEN amount ELSE -amount END), 0) FROM posting;
