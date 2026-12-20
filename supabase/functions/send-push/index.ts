// Sanewise Web Push sender (Supabase Edge Function).
// Secrets required: VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT.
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

async function recipientsFor(table: string, r: any): Promise<{ ids: string[]; payload: any; urgency: string; ttl: number } | null> {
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
  return null;
}

async function sendToUsers(ids: string[], payload: any, urgency: string, ttl: number) {
  const unique = [...new Set(ids.filter(Boolean))];
  if (!unique.length) return { sent: 0, removed: 0 };
  const { data: subs, error } = await supabase.from("push_subscriptions")
    .select("id,endpoint,p256dh,auth").in("user_id", unique);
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
  return { sent, removed, subscriptions: (subs || []).length };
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
      const result = await sendToUsers([user.id], {
        type: "test", title: "Sanewise push test",
        body: "Closed-app notifications are working on this phone.",
        tag: "sanewise-push-test", url: "./?view=notifications", view: "notifications",
      }, "high", 300);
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
    const result = await sendToUsers(plan.ids, plan.payload, plan.urgency, plan.ttl);
    return Response.json({ ok: true, table, ...result });
  } catch (e: any) {
    console.error(e);
    return Response.json({ error: String(e?.message || e) }, { status: 500 });
  }
});
