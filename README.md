# DairyFlow API — Render + Layerbase PostgreSQL

This project is the Node.js/Express backend for DairyFlow. It connects to the
Layerbase PostgreSQL database and can be deployed as a Render Web Service.

## Important deployment model

- PostgreSQL remains on Layerbase.
- Render hosts only the Node.js API.
- Android devices call the API over HTTPS.
- Android must never connect directly to PostgreSQL or contain database/JWT
  signing secrets.
- The Layerbase SQL editor is autocommit. This schema file intentionally has no
  `BEGIN`, `COMMIT`, or `ROLLBACK`.
- The Node.js backend still uses PostgreSQL transactions. PostgreSQL transactions
  work normally over the `pg` driver and are required for atomic sync/stock writes.

## 1. Initialize Layerbase

1. Back up any existing database.
2. Use a fresh/empty Layerbase PostgreSQL database for this schema.
3. Open Layerbase SQL Editor.
4. Paste and execute `db/schema.sql` in dependency order.
5. If the console stops on an error, fix it and resume at the failed statement.
   Do not blindly rerun policy/trigger creation statements after partial success.
6. Confirm the tables and RLS policies exist.

The schema is the current DairyFlow architecture: NUMERIC financial/quantity
columns, tenant-scoped composite foreign keys, RLS, device registration,
payment ledger, sync batches/mutations/conflicts and a change-event feed.

### RLS and database role requirement

RLS policies use transaction-local settings:
- `app.dairy_id`
- `app.user_id`
- `app.user_role`
- `app.auth_mode` (only for trusted backend authentication queries)

The backend sets these values only after validating the session. The custom
settings are NOT cryptographic authentication. Never give the PostgreSQL
connection string to Android or an untrusted client.

Use a non-superuser, non-table-owner runtime database role without BYPASSRLS.
Grant only the required table/sequence privileges. If Layerbase only provides an
owner connection, confirm its RLS behavior and role support with Layerbase before
production; table owners/superusers can bypass ordinary RLS unless FORCE RLS
applies (superusers/BYPASSRLS still bypass).

## 2. Deploy to Render

1. Push this folder to GitHub.
2. In Render choose **New → Blueprint** and select the repository, or create a
   Web Service manually.
3. If this folder is the repository root, leave Root Directory blank. If it is
   inside a monorepo, set Root Directory to this folder.
4. Build command: `npm install`
5. Start command: `npm start`
6. Health check path: `/health`
7. Add `DATABASE_URL` using the Layerbase connection string.
8. Set `JWT_SECRET` to a generated secret of at least 32 characters.
9. Confirm `DATABASE_SSL=true` and configure certificate verification according
   to Layerbase's connection instructions.

Do not enable an automatic schema migration on every web-service startup.
Apply the schema deliberately in Layerbase first, then deploy the API.

## 3. Test

- `GET /` — basic service status
- `GET /health` — checks API-to-PostgreSQL connectivity
- `POST /api/auth/register` — creates the cloud owner account
- `POST /api/auth/login` — returns a dairy-scoped JWT
- `GET /api/auth/me` — verifies the session
- `POST /api/devices/register` — registers an Android device
- `POST /api/sync` — pushes the current sync payload
- `GET /api/sync/pull?cursor=0&limit=200` — pulls change events
- `GET /api/dairies/:dairyId/summary` — own-dairy counts

Example health response:
```json
{"ok":true,"database":"connected"}
```

## 4. Android integration

Set the Render HTTPS base URL in your Android build configuration, for example:
`https://dairyflow-api.onrender.com`.

After owner login:
1. Store the JWT securely (Android Keystore-backed encrypted storage).
2. Register each device with a stable generated device ID using
   `POST /api/devices/register`.
3. Include `deviceId` in every `POST /api/sync` body.
4. Reuse `syncBatchId` for retries of the same logical batch.
5. Pull changes using the last successfully applied `nextCursor`.
6. Save the new cursor only after all returned changes have been applied locally.

Never put `DATABASE_URL`, `JWT_SECRET`, or a service-role key in the APK.

## 5. Current implementation boundaries — read before production

This package is a deployment and integration baseline, not a fully completed
accounting-grade sync engine.

- Push sync currently accepts the legacy array-based payload. The Android
  payload must include `dairyId`, `deviceId`, `syncBatchId`, and the arrays used
  by the handler.
- Batch retries are deduplicated by `(dairy_id, device_id, syncBatchId)`.
- Stock movement rows are applied under row locks; `stock_after` from the client
  is ignored and recomputed on the server. Product/raw-material catalog updates
  no longer overwrite existing current_stock on conflict.
- For stock correctness, the Android app must include one unique movement ID per
  logical stock event and must not create a second movement ID on retry.
- The handler still uses client `updatedAt` timestamps for several ordinary
  metadata upserts. The `version` column is generated server-side by a trigger,
  but full expected-version conflict enforcement and automatic `sync_conflicts`
  recording still need to be completed before treating concurrent edits to the
  same record as conflict-safe.
- `paymentTransactions` are inserted into the payment ledger, but reconciliation
  of payment ledger totals against `sales.paid_amount` / `purchases.paid_amount`
  must be implemented in the business service before relying on it for accounts.
- Pull endpoint returns change events and current record snapshots. A production
  client should coalesce repeated events for the same record and handle deleted
  records/tombstones explicitly.
- The change cursor is a PostgreSQL BIGINT. Keep it as a decimal string in the
  Android client to avoid integer precision issues.
- Rate limiting in this starter uses process memory. For multiple Render
  instances, use a shared rate-limit store.

## 6. Local checks

```bash
npm install
npm run check
npm start
```

Configure `.env` locally from `.env.example`; never commit `.env`.


## Sync request minimum contract

Every sync request must include a registered `deviceId` and a stable batch ID.
Example (other arrays can be empty):

```json
{
  "syncBatchId": "uuid-for-this-batch",
  "dairyId": "the-dairy-id-from-login",
  "deviceId": "stable-android-installation-id",
  "triggerType": "MANUAL",
  "clientTimestamp": 1797700000000,
  "appVersion": "1.0.0",
  "products": [],
  "rawMaterials": [],
  "rawMaterialMovements": [],
  "stockMovements": []
}
```

Register the device first:

```http
POST /api/devices/register
Authorization: Bearer <JWT>
Content-Type: application/json

{
  "deviceId": "stable-android-installation-id",
  "deviceName": "Owner phone",
  "appVersion": "1.0.0"
}
```

The stock movement payload's `quantityDelta` is applied against the current
server stock while the inventory row is locked. The client-provided `stockAfter`
is ignored. The Android app must generate a stable unique movement `id` and
reuse it for retries; never create a new movement ID for a retry.
