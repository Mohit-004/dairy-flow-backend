require("dotenv").config();

const crypto = require("crypto");
const express = require("express");
const helmet = require("helmet");
const rateLimit = require("express-rate-limit");
const { pool, withTenant, withAuthContext } = require("./db");
const { hashPassword, verifyPassword, signToken, requireAuth } = require("./auth");
const { processSyncPayload, pullChanges } = require("./syncHandler");

const app = express();
const PORT = Number(process.env.PORT || 3000);

app.disable("x-powered-by");
app.use(helmet());
app.use(express.json({ limit: process.env.MAX_PAYLOAD_SIZE || "5mb" }));

const authLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  limit: 10,
  standardHeaders: "draft-8",
  legacyHeaders: false,
  message: { ok: false, error: "Too many authentication attempts. Try again later." },
});

app.get("/", (_req, res) =>
  res.json({ ok: true, service: "dairyflow-api", status: "running" })
);

app.get("/health", async (_req, res) => {
  try {
    await pool.query("SELECT 1");
    res.status(200).json({ ok: true, database: "connected" });
  } catch (err) {
    console.error("Health check failed:", err.message);
    res.status(503).json({ ok: false, database: "unavailable" });
  }
});

// Public registration. The dairy ID is a client-generated local ID; collisions
// are rejected, never silently attached to an existing dairy.
app.post("/api/auth/register", authLimiter, async (req, res) => {
  const b = req.body || {};
  const dairyId = String(b.dairyId || "").trim();
  const businessName = String(b.businessName || "").trim();
  const ownerName = String(b.ownerName || "").trim();
  const mobileNumber = String(b.mobileNumber || "").trim();
  const password = String(b.password || "");
  const email = b.email ? String(b.email).trim() : null;
  const address = String(b.address || "").trim();
  const city = String(b.city || "").trim();
  const state = String(b.state || "").trim();
  const pinCode = String(b.pinCode || "").trim();

  if (![dairyId, businessName, ownerName, mobileNumber, address, city, state, pinCode].every(Boolean)) {
    return res.status(400).json({ ok: false, error: "Complete dairy and owner details are required." });
  }
  if (mobileNumber.replace(/\D/g, "").length < 10) {
    return res.status(400).json({ ok: false, error: "Enter a valid mobile number." });
  }
  if (password.length < 10) {
    return res.status(400).json({ ok: false, error: "Password must contain at least 10 characters." });
  }

  try {
    const passwordHash = await hashPassword(password);
    const accountId = crypto.randomUUID();
    const now = Date.now();

    await withAuthContext(async (client) => {
      await client.query(
        `SELECT set_config('app.dairy_id', $1, true)`,
        [dairyId]
      );
      await client.query(
        `INSERT INTO dairies
         (id,business_name,owner_name,mobile_number,email,address,city,state,pin_code,created_at,updated_at)
         VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$10)`,
        [dairyId,businessName,ownerName,mobileNumber,email,address,city,state,pinCode,now]
      );
      await client.query(
        `INSERT INTO cloud_accounts
         (id,dairy_id,mobile_number,password_hash,owner_name,role)
         VALUES ($1,$2,$3,$4,$5,'OWNER')`,
        [accountId,dairyId,mobileNumber,passwordHash,ownerName]
      );
    });

    const session = signToken({ sub: accountId, dairyId, role: "OWNER", mobileNumber });
    return res.status(201).json({
      ok: true, ...session, dairyId, ownerName, mobileNumber,
    });
  } catch (err) {
    if (err.code === "23505") {
      return res.status(409).json({ ok: false, error: "Dairy ID or mobile number is already registered." });
    }
    console.error("Registration failed:", err.message);
    return res.status(500).json({ ok: false, error: "Could not register cloud account." });
  }
});

app.post("/api/auth/login", authLimiter, async (req, res) => {
  const mobileNumber = String(req.body?.mobileNumber || "").trim();
  const password = String(req.body?.password || "");
  if (!mobileNumber || !password) {
    return res.status(400).json({ ok: false, error: "Mobile number and password are required." });
  }

  try {
    const account = await withAuthContext(async (client) => {
      const result = await client.query(
        `SELECT id,dairy_id,mobile_number,password_hash,owner_name,role,is_active
         FROM cloud_accounts WHERE mobile_number=$1 LIMIT 1`,
        [mobileNumber]
      );
      return result.rows[0] || null;
    });

    if (!account || !account.is_active || !(await verifyPassword(password, account.password_hash))) {
      return res.status(401).json({ ok: false, error: "Invalid mobile number or password." });
    }

    const session = signToken({
      sub: account.id, dairyId: account.dairy_id,
      role: account.role, mobileNumber: account.mobile_number,
    });
    return res.json({
      ok: true, ...session, dairyId: account.dairy_id,
      ownerName: account.owner_name, mobileNumber: account.mobile_number,
    });
  } catch (err) {
    console.error("Login failed:", err.message);
    return res.status(500).json({ ok: false, error: "Could not sign in right now." });
  }
});

app.get("/api/auth/me", requireAuth, async (req, res) => {
  try {
    const account = await withTenant(req.auth.dairyId, req.auth.accountId, req.auth.role, async (client) => {
      const result = await client.query(
        `SELECT id,mobile_number,owner_name,role,is_active
         FROM cloud_accounts WHERE id=$1 AND dairy_id=$2`,
        [req.auth.accountId, req.auth.dairyId]
      );
      return result.rows[0] || null;
    });
    if (!account || !account.is_active) {
      return res.status(401).json({ ok: false, error: "Account is inactive." });
    }
    return res.json({ ok: true, dairyId: req.auth.dairyId, role: account.role, mobileNumber: account.mobile_number });
  } catch (err) {
    console.error("Session check failed:", err.message);
    return res.status(500).json({ ok: false, error: "Could not verify session." });
  }
});

// Register each Android installation before it is allowed to sync.
app.post("/api/devices/register", requireAuth, async (req, res) => {
  const deviceId = String(req.body?.deviceId || "").trim();
  const deviceName = String(req.body?.deviceName || "Android device").trim();
  const appVersion = req.body?.appVersion ? String(req.body.appVersion) : null;
  if (!deviceId) return res.status(400).json({ ok: false, error: "deviceId is required." });

  try {
    await withTenant(req.auth.dairyId, req.auth.accountId, req.auth.role, async (client) => {
      await client.query(
        `INSERT INTO device_registrations
         (id,dairy_id,device_name,platform,app_version,last_seen_at,is_active)
         VALUES ($1,$2,$3,'ANDROID',$4,NOW(),TRUE)
         ON CONFLICT (id) DO UPDATE SET
           device_name=EXCLUDED.device_name, app_version=EXCLUDED.app_version,
           last_seen_at=NOW(), is_active=TRUE
         WHERE device_registrations.dairy_id=EXCLUDED.dairy_id`,
        [deviceId, req.auth.dairyId, deviceName, appVersion]
      );
    });
    return res.status(201).json({ ok: true, deviceId });
  } catch (err) {
    console.error("Device registration failed:", err.message);
    return res.status(500).json({ ok: false, error: "Could not register device." });
  }
});

app.get("/api/sync", requireAuth, (req, res) => {
  res.json({ ok: true, dairyId: req.auth.dairyId, message: "Sync API ready.", timestamp: Date.now() });
});

app.post("/api/sync", requireAuth, async (req, res) => {
  try {
    const body = req.body || {};
    if (String(body.dairyId || "") !== req.auth.dairyId) {
      return res.status(403).json({ ok: false, error: "Payload dairy does not match authenticated dairy." });
    }
    const result = await processSyncPayload(pool, body, req.auth);
    return res.status(200).json({ ok: true, ...result });
  } catch (err) {
    console.error("Sync push failed:", err.message);
    const validation = err.statusCode === 400 || err.statusCode === 403;
    return res.status(validation ? err.statusCode : 500).json({
      ok: false, error: validation ? err.message : "Failed to process sync batch.",
    });
  }
});

// Incremental pull. Cursor is the last fully applied change_id.
app.get("/api/sync/pull", requireAuth, async (req, res) => {
  const cursor = String(req.query.cursor || "0");
  const limit = Math.min(500, Math.max(1, Number(req.query.limit || 200)));
  if (!/^\\d+$/.test(cursor) || !Number.isInteger(limit)) {
    return res.status(400).json({ ok: false, error: "cursor must be a non-negative integer string." });
  }
  try {
    const result = await pullChanges(pool, req.auth, cursor, limit);
    return res.json({ ok: true, ...result });
  } catch (err) {
    console.error("Sync pull failed:", err.message);
    return res.status(500).json({ ok: false, error: "Could not pull changes." });
  }
});

app.get("/api/dairies/:dairyId/summary", requireAuth, async (req, res) => {
  if (req.params.dairyId !== req.auth.dairyId) {
    return res.status(403).json({ ok: false, error: "Forbidden." });
  }
  try {
    const counts = await withTenant(req.auth.dairyId, req.auth.accountId, req.auth.role, async (client) => {
      const result = await client.query(
        `SELECT
          (SELECT COUNT(*)::int FROM products WHERE dairy_id=$1 AND is_deleted=FALSE) AS products,
          (SELECT COUNT(*)::int FROM raw_materials WHERE dairy_id=$1 AND is_deleted=FALSE) AS raw_materials,
          (SELECT COUNT(*)::int FROM purchases WHERE dairy_id=$1 AND is_deleted=FALSE) AS purchases,
          (SELECT COUNT(*)::int FROM sales WHERE dairy_id=$1 AND is_deleted=FALSE) AS sales,
          (SELECT COUNT(*)::int FROM productions WHERE dairy_id=$1 AND is_deleted=FALSE) AS productions,
          (SELECT COUNT(*)::int FROM expenses WHERE dairy_id=$1 AND is_deleted=FALSE) AS expenses,
          (SELECT COUNT(*)::int FROM staff WHERE dairy_id=$1 AND is_deleted=FALSE) AS staff,
          (SELECT MAX(received_at) FROM sync_batches WHERE dairy_id=$1) AS last_sync_at`,
        [req.auth.dairyId]
      );
      return result.rows[0];
    });
    return res.json({ ok: true, dairyId: req.auth.dairyId, counts });
  } catch (err) {
    console.error("Summary query failed:", err.message);
    return res.status(500).json({ ok: false, error: "Failed to load dairy summary." });
  }
});

app.use((err, _req, res, _next) => {
  if (err.type === "entity.parse.failed") return res.status(400).json({ ok: false, error: "Invalid JSON." });
  if (err.type === "entity.too.large") return res.status(413).json({ ok: false, error: "Payload too large." });
  console.error("Unhandled API error:", err.message);
  return res.status(500).json({ ok: false, error: "Internal server error." });
});

async function start() {
  await pool.query("SELECT 1");
  app.listen(PORT, "0.0.0.0", () => console.log(`DairyFlow API listening on ${PORT}`));
}

start().catch((err) => {
  console.error("Startup failed:", err.message);
  process.exit(1);
});
