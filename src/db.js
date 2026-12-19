const { Pool } = require("pg");

const databaseUrl = process.env.DATABASE_URL;
if (!databaseUrl) {
  throw new Error("DATABASE_URL is required.");
}

function sslConfig() {
  const mode = String(process.env.DATABASE_SSL || "true").toLowerCase();
  if (["false", "disable", "0"].includes(mode)) return false;

  const rejectUnauthorized =
    String(process.env.DATABASE_SSL_REJECT_UNAUTHORIZED || "true").toLowerCase() === "true";

  return { rejectUnauthorized };
}

const pool = new Pool({
  connectionString: databaseUrl,
  ssl: sslConfig(),
  max: Number(process.env.PG_POOL_MAX || 5),
  idleTimeoutMillis: 30_000,
  connectionTimeoutMillis: 15_000,
  statement_timeout: Number(process.env.PG_STATEMENT_TIMEOUT_MS || 30_000),
});

pool.on("error", (err) => {
  console.error("Idle PostgreSQL client error:", err.message);
});

/**
 * Always scope tenant operations inside one transaction and one checked-out
 * connection. The tenant/user/role values must come from verified JWT claims,
 * never directly from request JSON.
 */
async function withTenant(dairyId, userId, role, callback) {
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    await client.query(
      `SELECT
         set_config('app.dairy_id', $1, true),
         set_config('app.user_id', $2, true),
         set_config('app.user_role', $3, true)`,
      [dairyId, userId || "", role || "STAFF"]
    );
    const result = await callback(client);
    await client.query("COMMIT");
    return result;
  } catch (err) {
    try { await client.query("ROLLBACK"); } catch (_) {}
    throw err;
  } finally {
    client.release();
  }
}

async function withAuthContext(callback) {
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    await client.query("SELECT set_config('app.auth_mode', 'true', true)");
    const result = await callback(client);
    await client.query("COMMIT");
    return result;
  } catch (err) {
    try { await client.query("ROLLBACK"); } catch (_) {}
    throw err;
  } finally {
    client.release();
  }
}

module.exports = { pool, withTenant, withAuthContext };
