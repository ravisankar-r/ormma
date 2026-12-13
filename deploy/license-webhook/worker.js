/**
 * Ormma Offline Ed25519 License Webhook — Reference Cloudflare Worker
 *
 * Verifies incoming Merchant-of-Record webhooks (Lemon Squeezy or Paddle),
 * generates a signed offline `ORMMA1-<base64url(payload)>.<base64url(sig)>`
 * license key using Web Crypto Ed25519 (zero license server needed by Ormma.app!),
 * and emails the license key + `.ormmalicense` attachment via Resend.
 *
 * Required Cloudflare Worker Secrets (`wrangler secret put ...`):
 *   - ORMMA_ED25519_PRIVATE_KEY_B64 : 32-byte raw Curve25519 seed (base64 from `ormma-license-tool.swift keygen`)
 *   - WEBHOOK_SECRET                : Lemon Squeezy signing secret (or Paddle webhook secret)
 *   - RESEND_API_KEY                : Resend API key for transactional delivery
 *   - FROM_EMAIL                    : e.g. "Ormma <licenses@ormma.app>"
 */

// PKCS#8 DER prefix wrapping a 32-byte raw Ed25519 seed (RFC 8410)
const ED25519_PKCS8_PREFIX = new Uint8Array([
  0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
  0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20
]);

function toBase64URL(bytes) {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromBase64(b64) {
  const binary = atob(b64.trim());
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

function constantTimeEqualHex(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function verifyLemonSqueezyHMAC(rawBody, signatureHeader, secret) {
  if (!signatureHeader || !secret) return false;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(rawBody)));
  const hex = Array.from(mac).map((b) => b.toString(16).padStart(2, "0")).join("");
  return constantTimeEqualHex(hex, signatureHeader.trim().toLowerCase());
}

async function importEd25519PrivateKey(rawSeedBase64) {
  const seed = fromBase64(rawSeedBase64);
  if (seed.length !== 32) {
    throw new Error("Expected 32-byte raw Ed25519 seed in ORMMA_ED25519_PRIVATE_KEY_B64");
  }
  const pkcs8 = new Uint8Array(ED25519_PKCS8_PREFIX.length + seed.length);
  pkcs8.set(ED25519_PKCS8_PREFIX, 0);
  pkcs8.set(seed, ED25519_PKCS8_PREFIX.length);
  return crypto.subtle.importKey("pkcs8", pkcs8, { name: "Ed25519" }, false, ["sign"]);
}

async function deriveOpaqueBuyerId(orderId, email) {
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`ormma-buyer-v1:${orderId}:${email}`))
  );
  const hex = Array.from(digest.slice(0, 4)).map((b) => b.toString(16).padStart(2, "0")).join("").toUpperCase();
  return `ORM-${hex}`;
}

async function signOrmmaLicense({ name, buyerId, edition = "Personal" }, privateKey) {
  const issuedAt = new Date().toISOString().slice(0, 10);
  // Sorted keys matching Swift `JSONEncoder` `.sortedKeys` (opaque buyerId — no buyer email embedded in .ormmalicense)
  const payloadObj = { buyerId, edition, issuedAt, name };
  const payloadBytes = new TextEncoder().encode(JSON.stringify(payloadObj));
  const sigBytes = new Uint8Array(await crypto.subtle.sign({ name: "Ed25519" }, privateKey, payloadBytes));
  return `ORMMA1-${toBase64URL(payloadBytes)}.${toBase64URL(sigBytes)}`;
}

async function sendLicenseEmail({ to, name, licenseKey, env }) {
  const fileB64 = btoa(licenseKey + "\n");
  const resp = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${env.RESEND_API_KEY}`,
      "Content-Type": "application/json"
    },
    body: JSON.stringify({
      from: env.FROM_EMAIL || "Ormma <licenses@ormma.app>",
      to: [to],
      subject: "Your Ormma Offline License Key",
      text: [
        `Hi ${name},`,
        "",
        "Thank you for purchasing Ormma! Your license works 100% offline — no account, no subscription, and no phone-home verification.",
        "",
        "Option 1: Double-click (or drag onto the Ormma window) the attached Ormma.ormmalicense file.",
        "Option 2: Open Ormma → Settings → License and paste this key:",
        "",
        licenseKey,
        "",
        "Keep this email for your records. If you ever need help, reply to support@ormma.app.",
        "",
        "— Ormma"
      ].join("\n"),
      attachments: [
        {
          filename: "Ormma.ormmalicense",
          content: fileB64
        }
      ]
    })
  });
  if (!resp.ok) {
    throw new Error(`Resend API error ${resp.status}: ${await resp.text()}`);
  }
}

export default {
  async fetch(request, env) {
    if (request.method !== "POST") {
      return new Response("Method Not Allowed", { status: 405 });
    }

    const rawBody = await request.text();
    const sig = request.headers.get("X-Signature") || "";
    const valid = await verifyLemonSqueezyHMAC(rawBody, sig, env.WEBHOOK_SECRET);
    if (!valid) {
      return new Response("Invalid signature", { status: 401 });
    }

    let event;
    try {
      event = JSON.parse(rawBody);
    } catch {
      return new Response("Invalid JSON", { status: 400 });
    }

    const eventName = event?.meta?.event_name;
    if (eventName !== "order_created") {
      return new Response(JSON.stringify({ ignored: eventName || "unknown" }), {
        status: 200,
        headers: { "Content-Type": "application/json" }
      });
    }

    const attrs = event?.data?.attributes || {};
    if (attrs.status && attrs.status !== "paid") {
      return new Response(JSON.stringify({ ignoredStatus: attrs.status }), { status: 200 });
    }

    const email = String(attrs.user_email || "").trim();
    const name = String(attrs.user_name || email.split("@")[0] || "Ormma Customer").trim();
    const edition = String(attrs.first_order_item?.variant_name || "Personal").trim();
    if (!email) {
      return new Response("Missing customer email", { status: 400 });
    }

    const orderId = String(event?.data?.id || Date.now());
    const buyerId = await deriveOpaqueBuyerId(orderId, email);
    const privateKey = await importEd25519PrivateKey(env.ORMMA_ED25519_PRIVATE_KEY_B64);
    const licenseKey = await signOrmmaLicense({ name, buyerId, edition }, privateKey);
    await sendLicenseEmail({ to: email, name, licenseKey, env });

    return new Response(JSON.stringify({ ok: true }), {
      status: 200,
      headers: { "Content-Type": "application/json" }
    });
  }
};
