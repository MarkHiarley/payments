# payments

A small Go HTTP service that moves funds between accounts: account creation, JWT login, and an idempotent transfer endpoint. Go 1.25.5, PostgreSQL 17, Gin, MIT.

## What it guarantees today

- **Atomic transfer.** Debit, credit, and the `transactions` insert run in one SQL transaction with `defer tx.Rollback()` and a single `tx.Commit()`. A failure leaves no partial transfer.
- **No negative balance.** `account.balance` has `CHECK (balance >= 0)`. An insufficient balance aborts the debit and rolls the whole transfer back.
- **Durable idempotency.** `transactions.external_id` is `UNIQUE`; the repository looks the row up by `external_id` inside the transfer transaction before touching any balance, and the insert is `ON CONFLICT (external_id) DO NOTHING`. A replay - seconds or days later - returns `200` `"transaction already processed"` and moves no money. There is no TTL and no cache to lose.
- **Typed errors.** PostgreSQL errors are translated into `apperr` kinds; unique violations are classified by constraint (`transactions_external_id_key`), never by driver text.

## Quickstart

```bash
make up     # first run: copies .env.example to .env, builds the image, starts the stack
```

Compose starts PostgreSQL, a one-shot `migrate` service (golang-migrate) and the API. The API only starts after the migrations succeed, so it never boots against a stale schema. `make help` lists `up`, `up-fast`, `down`, `logs`, `migrate`, `migrate-down`, `test`, `test-race`, `cover`, `ci-local`, `lint`, `build`, `fmt`, `run` and `e2e`.

| Variable | Used for |
|---|---|
| `POSTGRES_HOST` | Postgres host (`db` inside Compose) |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | Postgres credentials and database |
| `POSTGRES_PORT_EXTERNAL` | Host port for Postgres; also the port `make migrate` and `go run` connect to |
| `API_PORT` | Host port published for the API. The binary always listens on `:8080`, so use `API_PORT=8080`. |
| `JWT_SECRET_TOKEN` | HS256 signing secret (`change-me` is a placeholder) |

The defaults in `.env.example` match `docker-compose.yaml`.

```bash
# create an account
curl -s -X POST localhost:8080/api/v1/accounts \
  -H 'Content-Type: application/json' \
  -d '{"user_name":"Ada","user_cpf_cnpj":"12345678901","user_email":"ada@example.com","password":"secret123"}'
# log in; copy access_token into $ACCESS_TOKEN
curl -s -X POST localhost:8080/api/v1/login \
  -H 'Content-Type: application/json' \
  -d '{"email":"ada@example.com","password":"secret123"}'
# transfer from the logged-in user's account to another account id
curl -s -X POST localhost:8080/api/v1/transactions \
  -H "Authorization: Bearer $ACCESS_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"external_id":"txn-0001","to_account_id":"<destination-account-id>","amount":1000,"type":"TRANSFER","currency":"BRL"}'
```

## API

| Method | Path | Auth | Responses |
|---|---|---|---|
| `POST` | `/api/v1/accounts` | public | `201` created · `400` invalid JSON · `409` email or CPF/CNPJ already registered · `500` internal |
| `POST` | `/api/v1/login` | public | `200` access + refresh token · `400` invalid JSON · `401` invalid credentials |
| `POST` | `/api/v1/transactions` | JWT (`Authorization: Bearer <token>`) | `201` processed · `200` already processed · `400` invalid JSON · `401` missing/expired token · `404` account not found · `422` insufficient balance · `500` internal · `503` database unavailable |

`from_account_id` in the request body is ignored - the origin is the account of the JWT email. Errors use a `problem+json` envelope with a stable `code` (`ACCOUNT_NOT_FOUND`, `INSUFFICIENT_FUNDS`, `DUPLICATE_EXTERNAL_ID`, ...), so clients branch on the code and not on message text.

A replay is not an error: the same `external_id` returns `200` and never moves money twice, because the check and the insert happen in the database, inside the transfer transaction.

## Data model

```
account
  id            UUID PK DEFAULT gen_random_uuid()
  balance       BIGINT NOT NULL DEFAULT 0 CHECK (balance >= 0)
  user_name     VARCHAR(120) NOT NULL
  user_cpf_cnpj VARCHAR(14) UNIQUE NOT NULL
  user_email    VARCHAR(120) UNIQUE NOT NULL
  password_hash VARCHAR(255) NOT NULL
  blocked       BOOLEAN DEFAULT FALSE
  created_at    TIMESTAMPTZ DEFAULT CURRENT_TIMESTAMP
  -- indexes: user_cpf_cnpj, user_email, blocked

transactions
  id              UUID PK DEFAULT gen_random_uuid()
  external_id     VARCHAR(255) UNIQUE NOT NULL
  from_account_id UUID NOT NULL FK -> account(id)
  to_account_id   UUID NOT NULL FK -> account(id)
  type            VARCHAR(50) NOT NULL
  amount          BIGINT NOT NULL CHECK (amount >= 1)
  currency        VARCHAR(10) NOT NULL
  status          VARCHAR(50) NOT NULL
  created_at      TIMESTAMPTZ DEFAULT CURRENT_TIMESTAMP
  -- indexes: from_account_id, to_account_id, status, created_at DESC, type, (from_account_id, status)
```

Migration `000003` adds the append-only ledger and the internal accounts behind it:

```
journal_entry
  id, external_id TEXT UNIQUE, kind, actor_id FK -> account(id), created_at

posting
  seq BIGINT identity PK, entry_id FK -> journal_entry(id), account_id FK -> account(id),
  direction CHECK (DEBIT|CREDIT), amount > 0, currency, created_at
  UNIQUE (entry_id, account_id, direction)
  triggers: UPDATE/DELETE rejected, credits = debits per entry (deferred), currency must match the account

-- internal accounts: CASH, SETTLEMENT   -- views: account_balance, account_statement
```

### How a transfer is written

![Database transactions](docs/transacoes-db.png)

1. `SELECT id FROM transactions WHERE external_id = $1` - a hit means replay, no balance is touched;
2. `SELECT id FROM account ... FOR SHARE` on both accounts - a missing counterpart is `404`;
3. `UPDATE balance = balance - $1` and `UPDATE balance = balance + $1`;
4. `INSERT ... ON CONFLICT (external_id) DO NOTHING RETURNING id` - a concurrent duplicate gets no row back and its debit/credit are rolled back;
5. `COMMIT`.

Constraints that matter: `balance >= 0`, `amount >= 1`, both foreign keys, and `UNIQUE (external_id)`.

## Architecture

![Runtime architecture](docs/arquitetura.png)

```
client ──► middleware (JWT, problem+json handler) ──► controller (Gin) ──► usecase ──► repository ──► PostgreSQL
```

`cmd/api` wires everything; layers live in `internal/` (`auth`, `controllers`, `database/{migrations,postgres}`, `middleware`, `models`, `platform/{apperr,httpapi,pgxerr}`, `repository`, `usecases`). Migrations are golang-migrate files under `internal/database/migrations/`, applied by the `migrate` service or by `make migrate`. The transaction usecase depends on repository interfaces; the concrete Postgres implementation is wired in `main`.

Editable sources: `docs/arquitetura.html` and `docs/transacoes-db.html`.

## Decisions

| Decision | Alternative | Why | Cost |
|---|---|---|---|
| Idempotency in Postgres | Redis `SETNX` with a TTL | The guard lives where the money lives: one unique index, one lookup inside the same transaction, no second service to lose state. | One extra indexed `SELECT` per transfer. |
| `balance` as a column | Balance derived from append-only entries | A transfer is two `UPDATE`s plus one insert; reads need no aggregation. | Balance is mutable state; migration `000003` starts the ledger, but the API still writes the legacy model. |
| `FOR SHARE` on both accounts | Lock only the rows being updated | A missing counterpart is reported as `404` before any balance rule, so the error never depends on row order. | Two extra reads per transfer. |
| JWT HS256 | RS256 | One shared secret, no key distribution; adequate for a single service. | Every verifier can also mint tokens; no per-service key separation or rotation. |

## Known limitations

- The API still writes `transactions` plus `account.balance`; `journal_entry` and `posting` exist but are not written by the service yet.
- `account.blocked` is stored and selected in `FindByEmail`, but the transfer flow never checks it.
- The idempotency key is the global `external_id`, not scoped per account or tenant, so two clients can collide on the same key.
- `/login` issues a refresh token, but no endpoint exchanges it for a new access token.
- No reconciliation job comparing transfers with external settlement.
- Logging is `slog` plus Gin defaults; no metrics, no tracing.
- The repository integration tests need a reachable PostgreSQL and are skipped otherwise.

## What I'd do differently in production

- Append-only entries with the balance derived or snapshotted - `000003` is the first step.
- Transactional outbox for downstream effects.
- A versioned OpenAPI contract instead of README payloads.

## License

MIT - see `LICENSE`.
