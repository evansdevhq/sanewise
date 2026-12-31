// Sanewise Web Push sender (Supabase Edge Function).
// Secrets required: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT.
// Android FCM (optional, gated): SANEWISE_FCM_SERVICE_ACCOUNT_JSON =
// Sanewise Firebase (sanewise-aa16d) service-account JSON, Supabase
// secret only, never GitHub/chat. Tokens: public.device_tokens.
// WEBHOOK_SECRET is optional (see webhook auth below). SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided
// by Supabase automatically. The private VAPID key must never be committed
// to GitHub or placed in the browser code.
// deno-lint-ignore-file no-explicit-any
import { createClient } from "npm:@supabase/supabase-js@2.49.1";
import webpush from "npm:web-push@3.6.7";

const supabase = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") || "mailto:swissgunners@gmail.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

const APP = "https://evansdevhq.github.io/sanewise/";

function snippet(record: any): string {
  if (record.audio_url) return "Voice note";
  const body = String(record.body ?? record.content ?? "");
  if (body.startsWith("data:image/")) return "Photo";
  if (body.startsWith("__SANE_GROUP_REQUEST__")) return "Requested to join your group";
  return body.replace(/^\[reply\] [^:\n]+: [^\n]*\n/, "").slice(0, 120) || "New activity on Sanewise";
}

async function recipientsFor(table: string, r: any): Promise<{ ids: string[]; payload: any; urgency: string; ttl: number; app?: string } | null> {
  if (table === "messages") {
    if (!r.receiver_id || String(r.body || "").startsWith("__SANE_REACT__") || String(r.body || "").startsWith("__SANE_GROUP_") && !String(r.body).startsWith("__SANE_GROUP_REQUEST__")) return null;
    return { ids: [r.receiver_id], urgency: "high", ttl: 86400, payload: {
      type: "message", title: `New message from ${r.sender_name || "Someone"}`,
      body: snippet(r), tag: `sanewise-msg-${r.sender_id}`,
      url: `./?view=chat&with=${r.sender_id}`, view: "chat", with: r.sender_id } };
  }
  if (table === "group_messages") {
    const { data } = await supabase.from("group_members").select("user_id,status").eq("group_id", r.group_id);
    const ids = (data || []).filter((m: any) => m.user_id !== r.sender_id && String(m.status || "").toLowerCase() !== "pending").map((m: any) => m.user_id);
    const { data: group } = await supabase.from("groups").select("name").eq("id", r.group_id).maybeSingle();
    return { ids, urgency: "high", ttl: 86400, payload: {
      type: "group", title: group?.name || "Group message",
      body: `${r.sender_name || "Someone"}: ${snippet(r)}`, tag: `sanewise-group-${r.group_id}`,
      url: `./?view=group&group=${r.group_id}`, view: "group", group: r.group_id } };
  }
  if (table === "calls") {
    if (!r.receiver_id || String(r.status || "").toLowerCase() !== "ringing") return null;
    return { ids: [r.receiver_id], urgency: "high", ttl: 60, payload: {
      type: "call", title: "Incoming Sanewise voice call",
      body: `${r.caller_name || "Someone"} is calling you. Tap to open Sanewise.`,
      tag: `sanewise-call-${r.id}`, url: "./?view=chat&with=" + r.caller_id, view: "chat", with: r.caller_id } };
  }
  if (table === "posts") {
    const { data } = await supabase.from("friendships").select("requester_id,addressee_id,status")
      .or(`requester_id.eq.${r.author_id},addressee_id.eq.${r.author_id}`);
    const ids = (data || []).filter((f: any) => String(f.status || "").toLowerCase() === "accepted")
      .map((f: any) => f.requester_id === r.author_id ? f.addressee_id : f.requester_id);
    return { ids, urgency: "normal", ttl: 86400, payload: {
      type: "post", title: `${r.author_name || "Someone"} posted on Sanewise`,
      body: snippet(r), tag: `sanewise-post-${r.id}`, url: "./?view=home", view: "home" } };
  }
  if (table === "jblink_orders") {
    const { data } = await supabase.from("jblink_profiles").select("id,role")
      .in("role", ["owner", "manager"]);
    const ids = (data || []).map((p: any) => p.id);
    const ref = r.order_ref || ("#" + r.id);
    const who = r.customer_name ? ` from ${r.customer_name}` : "";
    const total = r.total_text ? ` · ${r.total_text}` : "";
    return { ids, app: "jblink", urgency: "high", ttl: 86400, payload: {
      type: "order", title: "JBLINK, new order, kindly respond",
      body: `Order ${ref}${who}${total}. Tap to open JBLINK Admin.`,
      tag: `jblink-order-${r.id}`, url: "https://evansdevhq.github.io/jblink/#/admin" } };
  }
  return null;
}

async function sendToUsers(ids: string[], payload: any, urgency: string, ttl: number, app = "sanewise") {
  const unique = [...new Set(ids.filter(Boolean))];
  if (!unique.length) return { sent: 0, removed: 0 };
  const { data: subs, error } = await supabase.from("push_subscriptions")
    .select("id,endpoint,p256dh,auth,app").in("user_id", unique)
    .or(app === "jblink" ? "app.eq.jblink" : "app.eq.sanewise,app.is.null");
  if (error) throw error;
  let sent = 0, removed = 0;
  await Promise.all((subs || []).map(async (s: any) => {
    try {
      await webpush.sendNotification(
        { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        JSON.stringify({ ...payload, timestamp: Date.now() }),
        { urgency, TTL: ttl },
      );
      sent++;
    } catch (e: any) {
      if (e?.statusCode === 404 || e?.statusCode === 410) {
        await supabase.from("push_subscriptions").delete().eq("id", s.id);
        removed++;
      } else console.error("push failed", e?.statusCode, e?.body || e?.message);
    }
  }));
  const fcm = app === "sanewise"
    ? await sendFcmToUsers(unique, payload, ttl)
    : { fcm: "skipped-not-sanewise" };
  return { sent, removed, subscriptions: (subs || []).length, ...fcm };
}


// ================= FCM (Sanewise Android app pop-ups) =================
// HTTP v1 API, OAuth2 token minted from the Sanewise Firebase service
// account in the SANEWISE_FCM_SERVICE_ACCOUNT_JSON secret (project
// sanewise-aa16d; separate secret name so it never clashes with the
// JBLINK FCM secret in this same Supabase project). Secret goes into
// Supabase only -- never chat, never GitHub. If absent, FCM is skipped
// gracefully (fcm: "skipped-no-fcm-secret") and Web Push still runs.
// Tokens come from public.device_tokens (supabase/device-tokens.sql).
let fcmTokenCache: { token: string; expiresAt: number } | null = null;

function b64url(bytes: Uint8Array): string {
  let bin = "";
  bytes.forEach((b) => { bin += String.fromCharCode(b); });
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function b64urlText(text: string): string {
  return b64url(new TextEncoder().encode(text));
}

async function fcmAccessToken(sa: any): Promise<string> {
  if (fcmTokenCache && fcmTokenCache.expiresAt > Date.now() + 60000) {
    return fcmTokenCache.token;
  }
  const now = Math.floor(Date.now() / 1000);
  const header = b64urlText(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64urlText(JSON.stringify({
    iss: sa.client_email,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: "https://oauth2.googleapis.com/token",
    iat: now,
    exp: now + 3600,
  }));
  const pem = String(sa.private_key || "")
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey(
    "pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"],
  );
  const signature = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${header}.${claims}`),
  );
  const jwt = `${header}.${claims}.${b64url(new Uint8Array(signature))}`;
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
  });
  if (!res.ok) throw new Error("fcm oauth " + res.status);
  const data = await res.json();
  fcmTokenCache = {
    token: data.access_token,
    expiresAt: Date.now() + (Number(data.expires_in || 3600) * 1000),
  };
  return fcmTokenCache.token;
}

async function fcmSendOne(
  projectId: string, accessToken: string, target: any,
  title: string, body: string, data: Record<string, string>,
): Promise<{ ok: boolean; status: string }> {
  try {
    const res = await fetch(
      `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`,
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          message: {
            ...target,
            // Data-only + high priority: the Sanewise app itself builds the
            // heads-up/call pop-up (a notification payload would
            // bypass the app when closed and could not pop up or ring).
            data: { ...data, title, body },
            android: { priority: "high", ttl: "3600s" },
          },
        }),
      },
    );
    if (res.ok) return { ok: true, status: "sent" };
    let status = "http-" + res.status;
    try {
      const err = await res.json();
      status = String(err?.error?.details?.[0]?.errorCode ||
        err?.error?.status || status);
    } catch { /* keep http status */ }
    return { ok: false, status };
  } catch (e: any) {
    return { ok: false, status: "error:" + String(e?.message || e).slice(0, 80) };
  }
}


async function sendFcmToUsers(ids: string[], payload: any, ttl: number): Promise<Record<string, any>> {
  const raw = Deno.env.get("SANEWISE_FCM_SERVICE_ACCOUNT_JSON") || "";
  if (!raw) return { fcm: "skipped-no-fcm-secret", fcm_tokens_sent: 0, fcm_tokens_failed: 0, fcm_tokens_removed: 0 };
  let sa: any;
  try {
    sa = JSON.parse(raw);
    if (!sa.project_id || !sa.client_email || !sa.private_key) throw new Error("missing fields");
  } catch {
    return { fcm: "skipped-bad-fcm-secret", fcm_tokens_sent: 0, fcm_tokens_failed: 0, fcm_tokens_removed: 0 };
  }
  try {
    const accessToken = await fcmAccessToken(sa);
    const data: Record<string, string> = {
      type: String(payload.type || "message"),
      url: String(payload.url || "./?view=notifications"),
      view: String(payload.view || ""),
      with: String(payload.with || ""),
      group: String(payload.group || ""),
      tag: String(payload.tag || ""),
    };
    const { data: rows, error } = await supabase.from("device_tokens")
      .select("id,token").in("user_id", ids)
      .eq("app", "sanewise").eq("platform", "android").limit(500);
    if (error) return { fcm: "table-missing-or-unreadable", fcm_tokens_sent: 0, fcm_tokens_failed: 0, fcm_tokens_removed: 0 };
    let sent = 0, failed = 0, removed = 0;
    for (const row of rows || []) {
      const r = await fcmSendOne(sa.project_id, accessToken, { token: row.token },
        String(payload.title || "Sanewise"), String(payload.body || "New activity on Sanewise"), data);
      if (r.ok) sent++;
      else {
        failed++;
        if (r.status === "UNREGISTERED" || r.status === "INVALID_ARGUMENT") {
          await supabase.from("device_tokens").delete().eq("id", row.id);
          removed++;
        }
      }
    }
    return { fcm: sent > 0 ? "sent" : (rows?.length ? "failed" : "no-tokens"),
      fcm_tokens_sent: sent, fcm_tokens_failed: failed, fcm_tokens_removed: removed };
  } catch (e: any) {
    console.error("sanewise fcm error", e?.message || e);
    return { fcm: "failed", fcm_tokens_sent: 0, fcm_tokens_failed: 0, fcm_tokens_removed: 0 };
  }
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  try {
    const body = await req.json().catch(() => ({}));
    // Authenticated self-test: { "test": true } with the user's JWT.
    if (body.test === true) {
      const auth = req.headers.get("Authorization") || "";
      const { data: { user } } = await supabase.auth.getUser(auth.replace("Bearer ", ""));
      if (!user) return Response.json({ error: "Sign in required" }, { status: 401 });
      const isJblink = body.app === "jblink";
      const result = await sendToUsers([user.id], isJblink ? {
        type: "order", title: "JBLINK, new order, kindly respond",
        body: "Test alert — closed-app order notifications are working on this phone.",
        tag: "jblink-order-test", url: "https://evansdevhq.github.io/jblink/#/admin",
      } : {
        type: "test", title: "Sanewise push test",
        body: "Closed-app notifications are working on this phone.",
        tag: "sanewise-push-test", url: "./?view=notifications", view: "notifications",
      }, "high", 300, isJblink ? "jblink" : "sanewise");
      return Response.json({ ok: true, ...result });
    }
    // Database webhook auth: accept Supabase's own service key, which the
    // Dashboard adds automatically for "Supabase Edge Functions" webhooks
    // (Authorization: Bearer <service_role> or apikey: <secret key>), or
    // the custom shared-secret header if configured.
    const bearer = (req.headers.get("Authorization") || "").replace("Bearer ", "");
    const apikey = req.headers.get("apikey") || "";
    let secretKeys: string[] = [];
    try { secretKeys = Object.values(JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}")); } catch {}
    const serviceRole = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
    const webhookSecret = Deno.env.get("WEBHOOK_SECRET") || "";
    const presented = [bearer, apikey].filter(Boolean);
    const authorised =
      presented.some((k) => (serviceRole && k === serviceRole) || secretKeys.includes(k)) ||
      (webhookSecret && req.headers.get("x-sanewise-webhook-secret") === webhookSecret);
    if (!authorised) {
      return Response.json({ error: "Unauthorized" }, { status: 401 });
    }
    const table = String(body.table || "");
    const record = body.record || {};
    if (body.type && body.type !== "INSERT") return Response.json({ ok: true, skipped: body.type });
    const plan = await recipientsFor(table, record);
    if (!plan) return Response.json({ ok: true, skipped: table });
    const result = await sendToUsers(plan.ids, plan.payload, plan.urgency, plan.ttl, plan.app || "sanewise");
    return Response.json({ ok: true, table, ...result });
  } catch (e: any) {
    console.error(e);
    return Response.json({ error: String(e?.message || e) }, { status: 500 });
  }
});
