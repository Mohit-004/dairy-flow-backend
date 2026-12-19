const crypto = require("crypto");

const ENV_JWT_SECRET = (process.env.JWT_SECRET || "").trim();
const JWT_SECRET =
  ENV_JWT_SECRET || crypto.randomBytes(32).toString("hex");
const USING_EPHEMERAL_SECRET = !ENV_JWT_SECRET;
const TOKEN_TTL_SECONDS = Math.max(
  300,
  Number(process.env.JWT_EXPIRES_SECONDS || 30 * 24 * 60 * 60)
);

function base64UrlEncode(input) {
  return Buffer.from(input)
    .toString("base64")
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");
}

function base64UrlDecode(input) {
  let b64 = input.replace(/-/g, "+").replace(/_/g, "/");
  while (b64.length % 4 !== 0) b64 += "=";
  return Buffer.from(b64, "base64").toString("utf8");
}

function hashPassword(password) {
  const salt = crypto.randomBytes(16).toString("hex");
  const derived = crypto.scryptSync(password, salt, 64).toString("hex");
  return `scrypt$${salt}$${derived}`;
}

function verifyPassword(password, storedHash) {
  if (typeof storedHash !== "string" || !storedHash.startsWith("scrypt$")) {
    return false;
  }
  const parts = storedHash.split("$");
  if (parts.length !== 3) return false;
  const [, salt, hexHash] = parts;
  const expected = Buffer.from(hexHash, "hex");
  const derived = crypto.scryptSync(password, salt, expected.length);
  if (expected.length !== derived.length) return false;
  return crypto.timingSafeEqual(expected, derived);
}

function signToken(claims) {
  const nowSec = Math.floor(Date.now() / 1000);
  const expSec = nowSec + TOKEN_TTL_SECONDS;
  const header = base64UrlEncode(JSON.stringify({ alg: "HS256", typ: "JWT" }));
  const payload = base64UrlEncode(
    JSON.stringify({ ...claims, iat: nowSec, exp: expSec })
  );
  const signingInput = `${header}.${payload}`;
  const signature = crypto
    .createHmac("sha256", JWT_SECRET)
    .update(signingInput)
    .digest("base64")
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");
  return {
    token: `${signingInput}.${signature}`,
    expiresAt: expSec * 1000,
  };
}

function verifyToken(token) {
  if (typeof token !== "string") return null;
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const [header, payload, signature] = parts;
  if (!header || !payload || !signature) return null;

  const signingInput = `${header}.${payload}`;
  const expectedSig = crypto
    .createHmac("sha256", JWT_SECRET)
    .update(signingInput)
    .digest("base64")
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");

  const sigBuf = Buffer.from(signature);
  const expBuf = Buffer.from(expectedSig);
  if (sigBuf.length !== expBuf.length) return null;
  if (!crypto.timingSafeEqual(sigBuf, expBuf)) return null;

  try {
    const parsedHeader = JSON.parse(base64UrlDecode(header));
    if (parsedHeader.alg !== "HS256") return null;
    const claims = JSON.parse(base64UrlDecode(payload));
    const nowSec = Math.floor(Date.now() / 1000);
    if (!claims.exp || nowSec >= claims.exp) return null;
    if (!claims.sub || !claims.dairyId) return null;
    return claims;
  } catch {
    return null;
  }
}

function requireAuth(req, res, next) {
  const header = req.headers.authorization || "";
  if (!header.startsWith("Bearer ")) {
    return res.status(401).json({
      ok: false,
      error: "Sign in required. Missing Bearer token.",
    });
  }
  const token = header.slice("Bearer ".length).trim();
  const claims = verifyToken(token);
  if (!claims) {
    return res.status(401).json({
      ok: false,
      error: "Session expired or invalid token. Please sign in again.",
    });
  }
  req.auth = {
    accountId: claims.sub,
    dairyId: claims.dairyId,
    role: claims.role || "OWNER",
    mobileNumber: claims.mobileNumber || "",
  };
  return next();
}

module.exports = {
  hashPassword,
  verifyPassword,
  signToken,
  verifyToken,
  requireAuth,
  USING_EPHEMERAL_SECRET,
};
