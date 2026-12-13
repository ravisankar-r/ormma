# Ormma Offline License Delivery Webhook

Reference Cloudflare Worker that listens for Merchant-of-Record `order_created` webhooks (Lemon Squeezy out of the box; adaptable to Paddle), signs a perpetual offline `ORMMA1-...` Ed25519 license key, and emails both the raw key and a ready-to-drop `Ormma.ormmalicense` attachment to the buyer.

**Ormma.app itself never calls this worker.** Verification happens 100% offline inside `LicenseManager.verify` using only the embedded 32-byte Ed25519 public key.

## One-Time Setup

1. Generate your production Ed25519 keypair locally (never commit the private key):
   ```bash
   swift scripts/ormma-license-tool.swift keygen
   ```
2. Paste the **PUBLIC** key into `Sources/OrmmaReadCore/LicenseManager.swift` (`defaultPublicKeyBase64`).
3. Store the **PRIVATE** key in your password manager and upload it to Cloudflare Workers:
   ```bash
   wrangler secret put ORMMA_ED25519_PRIVATE_KEY_B64
   wrangler secret put WEBHOOK_SECRET
   wrangler secret put RESEND_API_KEY
   ```
4. Deploy `worker.js` and configure the webhook URL in Lemon Squeezy (event: `order_created`).
5. Test manually with `scripts/ormma-license-tool.swift verify --public-key "<PUB>" --key "<GENERATED_KEY>"` and by dropping the emailed `.ormmalicense` file onto `Ormma.app`.
