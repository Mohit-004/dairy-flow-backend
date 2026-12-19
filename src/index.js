require("dotenv").config();

const crypto = require("crypto");
const express = require("express");
const helmet = require("helmet");
const { pool, runSchemaMigration } = require("./db");
const {
  hashPassword,
  verifyPassword,
  signToken,
  requireAuth,
  USING_EPHEMERAL_SECRET,
} = require("./auth");
const { processSyncPayload } = require("./syncHandler");

const app = express();
const PORT = Number(process.env.PORT || 3000);

app.disable("x-powered-by");
app.use(helmet());
app.use(express.json({ limit: process.env.MAX_PAYLOAD_SIZE || "10mb" }));

// Public liveness & DB health check for Render
app.get("/", (_req, res) => {
  res.json({ ok: true, service: "dairyflow-sync-api", status: "running" });
});

app.get("/health", async (_req, res) => {
  try {
    await pool.query("SELECT 1");
    res.json({ ok: true, database: "connected" });
  } catch (err) {
    console.error("Health check DB error:", err.message);
    res.status(503).json({ ok: false, database: "unavailable" });
  }
});

// Register a dairy's cloud owner account and return a per-dairy JWT
app.post("/api/auth/register", async (req, res) => {
  const body = req.body || {};
  const dairyId = String(body.dairyId || "").trim();
  const businessName = String(body.businessName || "").trim();
  const ownerName = String(body.ownerName || "").trim();
  const mobileNumber = String(body.mobileNumber || "").trim();
  const password = String(body.password || "");
  const email = body.email ? String(body.email).trim() : null;
  const address = String(body.address || "").trim();
  const city = String(body.city || "").trim();
  const state = String(body.state || "").trim();
  const pinCode = String(body.pinCode || "").trim();

  if (!dairyId || !businessName || !ownerName || !mobileNumber) {
    return res.status(400).json({
      ok: false,
      error: "dairyId, businessName, ownerName, and mobileNumber are required.",
    });
  }
  if (mobileNumber.replace(/\D/g, "").length < 10) {
    return res.status(400).json({ ok: false, error: "Enter a valid mobile number." });
  }
  if (password.length < 6) {
    return res.status(400).json({
      ok: false,
      error: "Cloud password must be at least 6 characters.",
    });
  }

  const client = await pool.connect();
  try {
    await client.query("BEGIN");

    const existingMobile = await client.query(
      "SELECT id FROM cloud_accounts WHERE mobile_number = $1 LIMIT 1",
      [mobileNumber]
    );
    if (existingMobile.rowCount > 0) {
      await client.query("ROLLBACK");
      return res.status(409).json({
        ok: false,
        error: "This mobile number already has a cloud account. Sign in instead.",
      });
    }

    const existingDairy = await client.query(
      "SELECT id FROM cloud_accounts WHERE dairy_id = $1 LIMIT 1",
      [dairyId]
    );
    if (existingDairy.rowCount > 0) {
      await client.query("ROLLBACK");
      return res.status(409).json({
        ok: false,
        error: "This dairy already has a cloud account. Sign in instead.",
      });
    }

    const nowMs = Date.now();
    await client.query(
      `INSERT INTO dairies (
        id, business_name, owner_name, mobile_number, email,
        address, city, state, pin_code, created_at, updated_at
      ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$10)
      ON CONFLICT (id) DO NOTHING`,
      [dairyId, businessName, ownerName, mobileNumber, email, address, city, state, pinCode, nowMs]
    );

    const accountId = crypto.randomUUID();
    const passwordHash = hashPassword(password);
    await client.query(
      `INSERT INTO cloud_accounts (
        id, dairy_id, mobile_number, password_hash, owner_name, role
      ) VALUES ($1,$2,$3,$4,$5,'OWNER')`,
      [accountId, dairyId, mobileNumber, passwordHash, ownerName]
    );

    await client.query("COMMIT");

    const { token, expiresAt } = signToken({
      sub: accountId,
      dairyId,
      role: "OWNER",
      mobileNumber,
    });
    return res.status(201).json({
      ok: true,
      token,
      expiresAt,
      dairyId,
      ownerName,
      mobileNumber,
    });
  } catch (err) {
    await client.query("ROLLBACK");
    console.error("Cloud register error:", err.message);
    return res.status(500).json({ ok: false, error: "Could not register cloud account." });
  } finally {
    client.release();
  }
});

// Sign in and issue a per-dairy JWT
app.post("/api/auth/login", async (req, res) => {
  const body = req.body || {};
  const mobileNumber = String(body.mobileNumber || "").trim();
  const password = String(body.password || "");
  if (!mobileNumber || !password) {
    return res.status(400).json({
      ok: false,
      error: "Mobile number and password are required.",
    });
  }

  try {
    const result = await pool.query(
      `SELECT id, dairy_id, mobile_number, password_hash, owner_name, role
       FROM cloud_accounts WHERE mobile_number = $1 LIMIT 1`,
      [mobileNumber]
    );
    if (result.rowCount === 0) {
      return res.status(401).json({ ok: false, error: "Invalid mobile number or password." });
    }
    const account = result.rows[0];
    if (!verifyPassword(password, account.password_hash)) {
      return res.status(401).json({ ok: false, error: "Invalid mobile number or password." });
    }

    const { token, expiresAt } = signToken({
      sub: account.id,
      dairyId: account.dairy_id,
      role: account.role,
      mobileNumber: account.mobile_number,
    });
    return res.json({
      ok: true,
      token,
      expiresAt,
      dairyId: account.dairy_id,
      ownerName: account.owner_name,
      mobileNumber: account.mobile_number,
    });
  } catch (err) {
    console.error("Cloud login error:", err.message);
    return res.status(500).json({ ok: false, error: "Could not sign in right now." });
  }
});

// Verify current session token
app.get("/api/auth/me", requireAuth, (req, res) => {
  res.json({
    ok: true,
    dairyId: req.auth.dairyId,
    role: req.auth.role,
    mobileNumber: req.auth.mobileNumber,
  });
});

// Protected connectivity check for Android "Test" button
app.get("/api/sync", requireAuth, (req, res) => {
  res.json({
    ok: true,
    message: "DairyFlow Render sync endpoint is ready.",
    dairyId: req.auth.dairyId,
    timestamp: Date.now(),
  });
});

// Protected push sync — strictly bound to the authenticated user's dairyId
app.post("/api/sync", requireAuth, async (req, res) => {
  try {
    const payloadDairyId =
      req.body && typeof req.body.dairyId === "string"
        ? req.body.dairyId.trim()
        : "";
    if (!payloadDairyId) {
      return res.status(400).json({ ok: false, error: "Missing dairyId in payload." });
    }
    if (payloadDairyId !== req.auth.dairyId) {
      return res.status(403).json({
        ok: false,
        error: "Token is not authorized for this dairy.",
      });
    }

    const headerDairyId = (req.headers["x-dairyflow-dairy-id"] || "").toString().trim();
    if (headerDairyId && headerDairyId !== req.auth.dairyId) {
      return res.status(403).json({
        ok: false,
        error: "Header dairy ID does not match authenticated dairy.",
      });
    }

    const summary = await processSyncPayload(pool, req.body);
    return res.status(200).json({
      ok: true,
      message: "Sync batch saved to PostgreSQL.",
      ...summary,
    });
  } catch (err) {
    console.error("Sync push failed:", err.message);
    const isValidation =
      err.message.startsWith("Invalid") ||
      err.message.startsWith("Request body") ||
      err.message.startsWith("Cross-dairy") ||
      err.message.includes("does not match");
    return res.status(isValidation ? 400 : 500).json({
      ok: false,
      error: isValidation ? err.message : "Failed to save sync batch.",
    });
  }
});

// Read-only summary of synced counts — strictly restricted to own dairy
app.get("/api/dairies/:dairyId/summary", requireAuth, async (req, res) => {
  const dairyId = (req.params.dairyId || "").trim();
  if (!dairyId || dairyId !== req.auth.dairyId) {
    return res.status(403).json({ ok: false, error: "Forbidden." });
  }
  try {
    const result = await pool.query(
      `SELECT
        (SELECT COUNT(*)::int FROM products WHERE dairy_id = $1 AND is_deleted = FALSE) AS products,
        (SELECT COUNT(*)::int FROM raw_materials WHERE dairy_id = $1 AND is_deleted = FALSE) AS raw_materials,
        (SELECT COUNT(*)::int FROM purchases WHERE dairy_id = $1 AND is_deleted = FALSE) AS purchases,
        (SELECT COUNT(*)::int FROM sales WHERE dairy_id = $1 AND is_deleted = FALSE) AS sales,
        (SELECT COUNT(*)::int FROM productions WHERE dairy_id = $1 AND is_deleted = FALSE) AS productions,
        (SELECT COUNT(*)::int FROM expenses WHERE dairy_id = $1 AND is_deleted = FALSE) AS expenses,
        (SELECT COUNT(*)::int FROM staff WHERE dairy_id = $1 AND is_deleted = FALSE) AS staff,
        (SELECT MAX(received_at) FROM sync_batches WHERE dairy_id = $1) AS last_sync_at`,
      [dairyId]
    );
    return res.json({ ok: true, dairyId, counts: result.rows[0] });
  } catch (err) {
    console.error("Summary query failed:", err.message);
    return res.status(500).json({ ok: false, error: "Failed to load dairy summary." });
  }
});

app.use((err, _req, res, next) => {
  if (err && err.type === "entity.parse.failed") {
    return res.status(400).json({ ok: false, error: "Invalid JSON payload." });
  }
  if (err && err.type === "entity.too.large") {
    return res.status(413).json({ ok: false, error: "Sync payload exceeds size limit." });
  }
  return next(err);
});

async function start() {
  if (!process.env.DATABASE_URL) {
    console.error("ERROR: DATABASE_URL is not set.");
    process.exit(1);
  }
  if (USING_EPHEMERAL_SECRET) {
    console.warn(
      "WARNING: JWT_SECRET is not set. Using an ephemeral in-memory secret; tokens will reset on server restart."
    );
  }
  if ((process.env.AUTO_MIGRATE || "true").toLowerCase() === "true") {
    await runSchemaMigration();
    console.log("Database schema verified.");
  }
  app.listen(PORT, "0.0.0.0", () => {
    console.log(`DairyFlow sync backend listening on port ${PORT}`);
  });
}

start().catch((err) => {
  console.error("Startup failed:", err.message);
  process.exit(1);
});
