const crypto = require("crypto");
const { promisify } = require("util");

const scrypt = promisify(crypto.scrypt);
const secret = String(process.env.JWT_SECRET || "").trim();
if (secret.length < 32) {
  throw new Error("JWT_SECRET must be configured with at least 32 characters.");
}
const ttl = Math.max(300, Number(process.env.JWT_EXPIRES_SECONDS || 86400 * 30));

function b64url(value) {
  return Buffer.from(value).toString("base64url");
}

async function hashPassword(password) {
  const salt = crypto.randomBytes(16).toString("hex");
  const derived = await scrypt(password, salt, 64);
  return `scrypt$${salt}$${Buffer.from(derived).toString("hex")}`;
}

async function verifyPassword(password, stored) {
  if (typeof stored !== "string") return false;
  const parts = stored.split("$");
  if (parts.length !== 3 || parts[0] !== "scrypt") return false;
  const expected = Buffer.from(parts[2], "hex");
  if (expected.length !== 64) return false;
  const actual = Buffer.from(await scrypt(password, parts[1], 64));
  return crypto.timingSafeEqual(expected, actual);
}

function signToken(claims) {
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: "HS256", typ: "JWT" }));
  const payload = b64url(JSON.stringify({ ...claims, iat: now, exp: now + ttl }));
  const input = `${header}.${payload}`;
  const signature = crypto.createHmac("sha256", secret).update(input).digest("base64url");
  return { token: `${input}.${signature}`, expiresAt: (now + ttl) * 1000 };
}

function verifyToken(token) {
  if (typeof token !== "string") return null;
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const [header, payload, signature] = parts;
  try {
    const parsedHeader = JSON.parse(Buffer.from(header, "base64url").toString("utf8"));
    if (parsedHeader.alg !== "HS256" || parsedHeader.typ !== "JWT") return null;

    const input = `${header}.${payload}`;
    const expected = crypto.createHmac("sha256", secret).update(input).digest();
    const actual = Buffer.from(signature, "base64url");
    if (actual.length !== expected.length || !crypto.timingSafeEqual(actual, expected)) return null;

    const claims = JSON.parse(Buffer.from(payload, "base64url").toString("utf8"));
    const now = Math.floor(Date.now() / 1000);
    if (!claims.sub || !claims.dairyId || !Number.isFinite(claims.exp) || now >= claims.exp) return null;
    return claims;
  } catch {
    return null;
  }
}

function requireAuth(req, res, next) {
  const header = req.headers.authorization || "";
  if (!header.startsWith("Bearer ")) {
    return res.status(401).json({ ok: false, error: "Bearer token required." });
  }
  const claims = verifyToken(header.slice(7).trim());
  if (!claims) {
    return res.status(401).json({ ok: false, error: "Invalid or expired session. Sign in again." });
  }
  req.auth = {
    accountId: claims.sub,
    dairyId: claims.dairyId,
    role: claims.role || "OWNER",
    mobileNumber: claims.mobileNumber || "",
  };
  return next();
}

module.exports = { hashPassword, verifyPassword, signToken, verifyToken, requireAuth };
