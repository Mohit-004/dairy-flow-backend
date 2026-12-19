const fs = require("fs");
const path = require("path");
const { Pool } = require("pg");

const databaseUrl = process.env.DATABASE_URL || "";

function buildSslConfig() {
  const mode = (process.env.DATABASE_SSL || "").toLowerCase();
  if (mode === "false" || mode === "disable") return false;
  if (
    databaseUrl.includes("localhost") ||
    databaseUrl.includes("127.0.0.1") ||
    databaseUrl.includes("10.0.2.2")
  ) {
    return mode === "true" || mode === "require"
      ? { rejectUnauthorized: false }
      : false;
  }
  return {
    rejectUnauthorized: process.env.DATABASE_SSL_REJECT_UNAUTHORIZED === "true",
  };
}

const pool = new Pool({
  connectionString: databaseUrl || undefined,
  ssl: buildSslConfig(),
  max: Number(process.env.PG_POOL_MAX || 10),
  idleTimeoutMillis: 30_000,
  connectionTimeoutMillis: 15_000,
});

async function runSchemaMigration() {
  const schemaPath = path.resolve(__dirname, "..", "db", "schema.sql");
  const sql = fs.readFileSync(schemaPath, "utf8");
  const client = await pool.connect();
  try {
    await client.query(sql);
  } finally {
    client.release();
  }
}

module.exports = { pool, runSchemaMigration };
