const { pool } = require("./db");
const { runSchemaMigration } = require("./db");

require("dotenv").config();

async function main() {
  if (!process.env.DATABASE_URL) {
    console.error("DATABASE_URL is missing. Set it in your environment or .env file.");
    process.exit(1);
  }
  await runSchemaMigration();
  console.log("DairyFlow PostgreSQL schema initialized successfully.");
  await pool.end();
}

main().catch((err) => {
  console.error("Schema migration failed:", err.message);
  process.exit(1);
});
