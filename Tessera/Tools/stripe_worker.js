/**
 * Tessera Stripe Fulfillment Worker
 *
 * A Cloudflare Worker that receives Stripe webhooks and automatically
 * generates + delivers license keys to customers. Zero infrastructure.
 *
 * Flow:
 * 1. Customer clicks a Stripe Checkout link on your site
 * 2. Customer pays via Stripe-hosted checkout
 * 3. Stripe sends a webhook to this worker
 * 4. Worker verifies the webhook signature
 * 5. Worker triggers the GitHub Action to generate a license
 * 6. GitHub Action generates the key and emails it to the customer
 *    (or the worker returns it via Stripe's metadata for a success page)
 *
 * Environment variables (set in Cloudflare dashboard):
 *   STRIPE_WEBHOOK_SECRET  — Stripe webhook signing secret (whsec_...)
 *   STRIPE_SECRET_KEY      — Stripe API secret key (sk_live_...)
 *   GITHUB_TOKEN           — GitHub PAT with repo + actions scope
 *   GITHUB_REPO            — e.g. "username/repo-with-tessera"
 *   GITHUB_WORKFLOW_ID     — e.g. "tessera-generate-license.yml"
 *   PAGES_REPO             — e.g. "username/username.github.io" (for license data)
 *   PAGES_DATA_PATH        — e.g. "licensing" (path within pages repo)
 *
 * Deploy:
 *   npx wrangler deploy TesseraTools/stripe_worker.js --name tessera-stripe
 */

export default {
  async fetch(request, env) {
    // Only accept POST to /webhook
    const url = new URL(request.url);

    if (url.pathname === "/health") {
      return new Response(JSON.stringify({ status: "ok", service: "tessera-stripe" }), {
        headers: { "Content-Type": "application/json" }
      });
    }

    if (request.method !== "POST" || url.pathname !== "/webhook") {
      return new Response("Not found", { status: 404 });
    }

    try {
      // Read the raw body for signature verification
      const body = await request.text();
      const signature = request.headers.get("stripe-signature");

      if (!signature) {
        return new Response("Missing signature", { status: 400 });
      }

      // Verify Stripe webhook signature
      const event = await verifyStripeWebhook(body, signature, env.STRIPE_WEBHOOK_SECRET);

      if (!event) {
        return new Response("Invalid signature", { status: 400 });
      }

      // Handle relevant events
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

        default:
          // Ignore other events
          break;
      }

      return new Response(JSON.stringify({ received: true }), {
        headers: { "Content-Type": "application/json" }
      });
    } catch (err) {
      console.error("Webhook error:", err);
      return new Response(JSON.stringify({ error: err.message }), {
        status: 500,
        headers: { "Content-Type": "application/json" }
      });
    }
  }
};

// --- Event Handlers ---

async function handleCheckoutCompleted(session, env) {
  // Extract license parameters from Stripe Checkout metadata
  // Set these as metadata on your Stripe Price or Checkout Session:
  //   tier: "pro"
  //   duration_days: "365"
  //   features: "0"
  const metadata = session.metadata || {};
  const tier = metadata.tier || "personal";
  const durationDays = metadata.duration_days || "365";
  const features = metadata.features || "0";
  const customerEmail = session.customer_email || session.customer_details?.email || "";
  const customerName = session.customer_details?.name || "";
  const nickname = customerName || customerEmail.split("@")[0] || "Customer";

  // Trigger GitHub Action to generate the license
  const result = await triggerLicenseGeneration(env, {
    tier,
    duration_days: durationDays,
    features,
    nickname,
    customer_email: customerEmail,
    stripe_session_id: session.id,
    stripe_customer_id: session.customer || ""
  });

  console.log(`License generation triggered for ${customerEmail}: workflow run ${result.id}`);
}

async function handleInvoicePaid(invoice, env) {
  // Subscription renewal — generate a fresh license key with the new expiry
  if (!invoice.subscription) return;

  // Skip the first invoice (already handled by checkout.session.completed)
  if (invoice.billing_reason === "subscription_create") return;

  // Get subscription details from Stripe
  const subscription = await stripeGet(`/v1/subscriptions/${invoice.subscription}`, env.STRIPE_SECRET_KEY);
  const metadata = subscription.metadata || {};

  if (!metadata.tier) return; // Not a Tessera-managed subscription

  const tier = metadata.tier;
  const interval = subscription.items?.data?.[0]?.price?.recurring?.interval || "year";
  const durationDays = interval === "month" ? "35" : "370"; // Slight buffer for grace
  const customerEmail = invoice.customer_email || "";
  const nickname = metadata.nickname || customerEmail.split("@")[0] || "Customer";
  const previousLicenseId = metadata.tessera_license_id || "";

  // Use the dedicated renewal workflow
  const renewalWorkflowId = env.GITHUB_RENEWAL_WORKFLOW_ID || "tessera-renew-license.yml";

  const response = await fetch(
    `https://api.github.com/repos/${env.GITHUB_REPO}/actions/workflows/${renewalWorkflowId}/dispatches`,
    {
      method: "POST",
      headers: {
        Authorization: `token ${env.GITHUB_TOKEN}`,
        Accept: "application/vnd.github.v3+json",
        "Content-Type": "application/json",
        "User-Agent": "Tessera-Stripe-Worker"
      },
      body: JSON.stringify({
        ref: "main",
        inputs: {
          previous_license_id: previousLicenseId,
          tier,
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

  if (!response.ok) {
    const text = await response.text();
    throw new Error(`GitHub renewal dispatch failed ${response.status}: ${text}`);
  }

  console.log(`Renewal license triggered for subscription ${invoice.subscription} (prev: ${previousLicenseId})`);
}

async function handleSubscriptionCanceled(subscription, env) {
  // When a subscription is canceled, we could auto-revoke the license
  // But that's aggressive — the license has an expiry built in, so it
  // will naturally stop working. Only revoke if explicitly desired.
  const metadata = subscription.metadata || {};
  const licenseId = metadata.license_id;

  if (licenseId && metadata.auto_revoke === "true") {
    console.log(`Subscription canceled, auto-revoking license ${licenseId}`);
    // Could trigger a revocation workflow here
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
        "User-Agent": "Tessera-Stripe-Worker"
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

  return { id: "dispatched" };
}

// --- Stripe Helpers ---

async function stripeGet(path, secretKey) {
  const response = await fetch(`https://api.stripe.com${path}`, {
    headers: {
      Authorization: `Bearer ${secretKey}`,
      "Content-Type": "application/x-www-form-urlencoded"
    }
  });
  return response.json();
}

/**
 * Verify Stripe webhook signature (v1 scheme).
 * Stripe uses HMAC-SHA256 with a timestamp to prevent replay attacks.
 */
async function verifyStripeWebhook(payload, sigHeader, secret) {
  const elements = sigHeader.split(",").reduce((acc, item) => {
    const [key, value] = item.split("=");
    acc[key.trim()] = value;
    return acc;
  }, {});

  const timestamp = elements["t"];
  const signature = elements["v1"];

  if (!timestamp || !signature) return null;

  // Check timestamp is within 5 minutes (prevent replay)
  const now = Math.floor(Date.now() / 1000);
  if (Math.abs(now - parseInt(timestamp)) > 300) return null;

  // Compute expected signature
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

  // Constant-time comparison
  if (expectedSig.length !== signature.length) return null;
  let mismatch = 0;
  for (let i = 0; i < expectedSig.length; i++) {
    mismatch |= expectedSig.charCodeAt(i) ^ signature.charCodeAt(i);
  }
  if (mismatch !== 0) return null;

  return JSON.parse(payload);
}
