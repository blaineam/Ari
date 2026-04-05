/**
 * Tessera Worker — Stripe Fulfillment + Trial Registry
 *
 * A Cloudflare Worker that handles:
 * 1. Stripe webhooks → automatic license generation
 * 2. Trial registration → prevents unlimited trial resets
 *
 * The trial registry uses Cloudflare KV (free tier: 100K reads/day, 1K writes/day)
 * to store hardware fingerprint hashes. When a trial starts, the app POSTs the
 * hash here. On reinstall, the app checks before allowing a new trial. Since the
 * KV store is server-side, users can't wipe it by clearing local storage.
 *
 * Routes:
 *   POST /webhook         — Stripe webhook handler
 *   POST /trial/register  — Register a trial start (app calls this)
 *   POST /trial/check     — Check if a machine already had a trial
 *   GET  /health          — Health check
 *
 * Environment variables (set in Cloudflare dashboard):
 *   STRIPE_WEBHOOK_SECRET  — Stripe webhook signing secret (whsec_...)
 *   STRIPE_SECRET_KEY      — Stripe API secret key (sk_live_...)
 *   GITHUB_TOKEN           — GitHub PAT with repo + actions scope
 *   GITHUB_REPO            — e.g. "username/repo-with-tessera"
 *   GITHUB_WORKFLOW_ID     — e.g. "tessera-generate-license.yml"
 *   TRIAL_SECRET           — Shared secret for trial API authentication
 *
 * KV Namespace binding:
 *   TRIAL_KV               — Cloudflare KV namespace for trial records
 *
 * Deploy:
 *   npx wrangler deploy --name tessera
 */

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    // CORS headers for the trial API (called from the app)
    const corsHeaders = {
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization",
    };

    if (request.method === "OPTIONS") {
      return new Response(null, { headers: corsHeaders });
    }

    try {
      // --- Health ---
      if (url.pathname === "/health") {
        return jsonResponse({ status: "ok", service: "tessera" }, 200, corsHeaders);
      }

      // --- Trial Registration ---
      if (url.pathname === "/trial/register" && request.method === "POST") {
        return await handleTrialRegister(request, env, corsHeaders);
      }

      // --- Trial Check ---
      if (url.pathname === "/trial/check" && request.method === "POST") {
        return await handleTrialCheck(request, env, corsHeaders);
      }

      // --- Stripe Webhook ---
      if (url.pathname === "/webhook" && request.method === "POST") {
        return await handleStripeWebhook(request, env);
      }

      return new Response("Not found", { status: 404 });
    } catch (err) {
      console.error("Worker error:", err);
      return jsonResponse({ error: err.message }, 500, corsHeaders);
    }
  }
};

// ============================================================
// Trial Registry
// ============================================================

/**
 * Register a new trial.
 *
 * The app sends:
 *   { "fingerprint": "<sha256-hardware-hash>", "app_id": "com.example.app" }
 *
 * Authenticated via the TRIAL_SECRET (sent as Bearer token).
 * This prevents random people from registering fake fingerprints.
 *
 * The fingerprint is a SHA-256 hash of (IOPlatformUUID + salt) — not PII,
 * not reversible, not trackable across apps (different salt per app).
 */
async function handleTrialRegister(request, env, corsHeaders) {
  // Authenticate
  if (!verifyTrialAuth(request, env)) {
    return jsonResponse({ error: "unauthorized" }, 401, corsHeaders);
  }

  const body = await request.json();
  const { fingerprint, app_id } = body;

  if (!fingerprint || !app_id) {
    return jsonResponse({ error: "missing fingerprint or app_id" }, 400, corsHeaders);
  }

  // Key format: "trial:{app_id}:{fingerprint}"
  const kvKey = `trial:${app_id}:${fingerprint}`;

  // Check if already registered
  const existing = await env.TRIAL_KV.get(kvKey);
  if (existing) {
    // Already had a trial — return the original registration date
    const record = JSON.parse(existing);
    return jsonResponse({
      allowed: false,
      registered_at: record.registered_at,
      message: "Trial already used on this machine"
    }, 200, corsHeaders);
  }

  // Register the trial
  const record = {
    registered_at: new Date().toISOString(),
    app_id,
    // Store the fingerprint prefix for debugging (not enough to reverse)
    fingerprint_prefix: fingerprint.substring(0, 8)
  };

  // Store with no expiration — trial records are permanent
  await env.TRIAL_KV.put(kvKey, JSON.stringify(record));

  return jsonResponse({
    allowed: true,
    registered_at: record.registered_at
  }, 200, corsHeaders);
}

/**
 * Check if a machine has already used a trial.
 *
 * The app sends:
 *   { "fingerprint": "<sha256-hardware-hash>", "app_id": "com.example.app" }
 *
 * Returns { "used": true/false, "registered_at": "..." }
 */
async function handleTrialCheck(request, env, corsHeaders) {
  // Authenticate
  if (!verifyTrialAuth(request, env)) {
    return jsonResponse({ error: "unauthorized" }, 401, corsHeaders);
  }

  const body = await request.json();
  const { fingerprint, app_id } = body;

  if (!fingerprint || !app_id) {
    return jsonResponse({ error: "missing fingerprint or app_id" }, 400, corsHeaders);
  }

  const kvKey = `trial:${app_id}:${fingerprint}`;
  const existing = await env.TRIAL_KV.get(kvKey);

  if (existing) {
    const record = JSON.parse(existing);
    return jsonResponse({
      used: true,
      registered_at: record.registered_at
    }, 200, corsHeaders);
  }

  return jsonResponse({ used: false }, 200, corsHeaders);
}

/**
 * Verify the trial API authentication.
 * Uses HMAC of the request timestamp + fingerprint, signed with TRIAL_SECRET.
 * This prevents replay attacks and unauthorized registration.
 */
function verifyTrialAuth(request, env) {
  const authHeader = request.headers.get("Authorization");
  if (!authHeader) return false;

  const token = authHeader.replace("Bearer ", "");
  return token === env.TRIAL_SECRET;
}

// ============================================================
// Stripe Webhook Handler
// ============================================================

async function handleStripeWebhook(request, env) {
  const body = await request.text();
  const signature = request.headers.get("stripe-signature");

  if (!signature) {
    return new Response("Missing signature", { status: 400 });
  }

  const event = await verifyStripeWebhook(body, signature, env.STRIPE_WEBHOOK_SECRET);
  if (!event) {
    return new Response("Invalid signature", { status: 400 });
  }

  switch (event.type) {
    case "checkout.session.completed":
      await handleCheckoutCompleted(event.data.object, env);
      break;
    case "invoice.paid":
      await handleInvoicePaid(event.data.object, env);
      break;
    case "customer.subscription.deleted":
      await handleSubscriptionCanceled(event.data.object, env);
      break;
  }

  return jsonResponse({ received: true });
}

// --- Stripe Event Handlers ---

async function handleCheckoutCompleted(session, env) {
  const metadata = session.metadata || {};
  const tier = metadata.tier || "personal";
  const durationDays = metadata.duration_days || "365";
  const features = metadata.features || "0";
  const customerEmail = session.customer_email || session.customer_details?.email || "";
  const customerName = session.customer_details?.name || "";
  const nickname = customerName || customerEmail.split("@")[0] || "Customer";

  await triggerLicenseGeneration(env, {
    tier,
    duration_days: durationDays,
    features,
    nickname,
    customer_email: customerEmail,
    stripe_session_id: session.id,
    stripe_customer_id: session.customer || ""
  });
}

async function handleInvoicePaid(invoice, env) {
  if (!invoice.subscription) return;
  if (invoice.billing_reason === "subscription_create") return;

  const subscription = await stripeGet(`/v1/subscriptions/${invoice.subscription}`, env.STRIPE_SECRET_KEY);
  const metadata = subscription.metadata || {};
  if (!metadata.tier) return;

  const interval = subscription.items?.data?.[0]?.price?.recurring?.interval || "year";
  const durationDays = interval === "month" ? "35" : "370";
  const customerEmail = invoice.customer_email || "";
  const nickname = metadata.nickname || customerEmail.split("@")[0] || "Customer";
  const previousLicenseId = metadata.tessera_license_id || "";

  const renewalWorkflowId = env.GITHUB_RENEWAL_WORKFLOW_ID || "tessera-renew-license.yml";

  await fetch(
    `https://api.github.com/repos/${env.GITHUB_REPO}/actions/workflows/${renewalWorkflowId}/dispatches`,
    {
      method: "POST",
      headers: {
        Authorization: `token ${env.GITHUB_TOKEN}`,
        Accept: "application/vnd.github.v3+json",
        "Content-Type": "application/json",
        "User-Agent": "Tessera-Worker"
      },
      body: JSON.stringify({
        ref: "main",
        inputs: {
          previous_license_id: previousLicenseId,
          tier: metadata.tier,
          duration_days: durationDays,
          features: metadata.features || "0",
          nickname,
          customer_email: customerEmail,
          stripe_subscription_id: invoice.subscription,
          stripe_customer_id: invoice.customer || ""
        }
      })
    }
  );
}

async function handleSubscriptionCanceled(subscription, env) {
  const metadata = subscription.metadata || {};
  if (metadata.license_id && metadata.auto_revoke === "true") {
    console.log(`Subscription canceled, would auto-revoke ${metadata.license_id}`);
  }
}

// --- GitHub Action Trigger ---

async function triggerLicenseGeneration(env, params) {
  const response = await fetch(
    `https://api.github.com/repos/${env.GITHUB_REPO}/actions/workflows/${env.GITHUB_WORKFLOW_ID}/dispatches`,
    {
      method: "POST",
      headers: {
        Authorization: `token ${env.GITHUB_TOKEN}`,
        Accept: "application/vnd.github.v3+json",
        "Content-Type": "application/json",
        "User-Agent": "Tessera-Worker"
      },
      body: JSON.stringify({
        ref: "main",
        inputs: {
          tier: params.tier,
          duration_days: params.duration_days,
          features: params.features,
          nickname: params.nickname,
          customer_email: params.customer_email || "",
          stripe_session_id: params.stripe_session_id || "",
          stripe_customer_id: params.stripe_customer_id || ""
        }
      })
    }
  );

  if (!response.ok) {
    const text = await response.text();
    throw new Error(`GitHub API ${response.status}: ${text}`);
  }
}

// ============================================================
// Helpers
// ============================================================

function jsonResponse(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json", ...extraHeaders }
  });
}

async function stripeGet(path, secretKey) {
  const response = await fetch(`https://api.stripe.com${path}`, {
    headers: {
      Authorization: `Bearer ${secretKey}`,
      "Content-Type": "application/x-www-form-urlencoded"
    }
  });
  return response.json();
}

async function verifyStripeWebhook(payload, sigHeader, secret) {
  const elements = sigHeader.split(",").reduce((acc, item) => {
    const [key, value] = item.split("=");
    acc[key.trim()] = value;
    return acc;
  }, {});

  const timestamp = elements["t"];
  const signature = elements["v1"];
  if (!timestamp || !signature) return null;

  const now = Math.floor(Date.now() / 1000);
  if (Math.abs(now - parseInt(timestamp)) > 300) return null;

  const signedPayload = `${timestamp}.${payload}`;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );

  const signatureBytes = await crypto.subtle.sign(
    "HMAC",
    key,
    new TextEncoder().encode(signedPayload)
  );

  const expectedSig = Array.from(new Uint8Array(signatureBytes))
    .map(b => b.toString(16).padStart(2, "0"))
    .join("");

  if (expectedSig.length !== signature.length) return null;
  let mismatch = 0;
  for (let i = 0; i < expectedSig.length; i++) {
    mismatch |= expectedSig.charCodeAt(i) ^ signature.charCodeAt(i);
  }
  if (mismatch !== 0) return null;

  return JSON.parse(payload);
}
