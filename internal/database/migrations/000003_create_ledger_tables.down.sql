DROP VIEW IF EXISTS account_statement;
DROP VIEW IF EXISTS account_balance;

DROP TRIGGER IF EXISTS posting_balanced ON posting;
DROP TRIGGER IF EXISTS posting_currency_guard ON posting;
DROP TRIGGER IF EXISTS posting_append_only ON posting;
DROP TRIGGER IF EXISTS journal_entry_append_only ON journal_entry;

DROP FUNCTION IF EXISTS ledger_assert_balanced();
DROP FUNCTION IF EXISTS posting_assert_account_currency();
DROP FUNCTION IF EXISTS ledger_forbid_mutation();

DROP TABLE IF EXISTS posting;
DROP TABLE IF EXISTS journal_entry;

DELETE FROM account WHERE kind = 'INTERNAL';

ALTER TABLE account DROP CONSTRAINT IF EXISTS account_internal_requires_code;
ALTER TABLE account ALTER COLUMN user_cpf_cnpj SET NOT NULL;
ALTER TABLE account ALTER COLUMN user_email SET NOT NULL;

ALTER TABLE account
    DROP COLUMN IF EXISTS currency,
    DROP COLUMN IF EXISTS code,
    DROP COLUMN IF EXISTS kind;
