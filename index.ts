// Starts a membership payment. Runs on Supabase's servers: the Paystack secret key never reaches the browser.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
const SITE = Deno.env.get("SITE_URL") ?? "https://hashcloud.pages.dev";
const cors = { "Access-Control-Allow-Origin": SITE, "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!, anon = Deno.env.get("SUPABASE_ANON_KEY")!, svc = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, psk = Deno.env.get("PAYSTACK_SECRET_KEY");
    if (!psk) return json({ error: "payments_not_configured" }, 503);
    const uc = createClient(url, anon, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: { user } } = await uc.auth.getUser();
    if (!user) return json({ error: "not_signed_in" }, 401);
    const { plan_id } = await req.json();
    const db = createClient(url, svc);
    const { data: cfg } = await db.from("payment_config").select("*").eq("id", 1).single();
    if (!cfg?.enabled) return json({ error: "payments_closed" }, 403);
    const { data: price } = await db.from("membership_plan_prices").select("amount_minor,currency,is_active").eq("plan_id", plan_id).eq("currency", cfg.charge_currency).maybeSingle();
    if (!price || !price.is_active) return json({ error: "price_not_set" }, 400);
    const { data: tgt } = await db.from("membership_plans").select("sort_order,is_active").eq("id", plan_id).maybeSingle();
    if (!tgt || !tgt.is_active) return json({ error: "plan_unavailable" }, 400);
    const { data: cur } = await db.from("memberships").select("membership_plans(sort_order)").eq("user_id", user.id).eq("status", "active").maybeSingle();
    // deno-lint-ignore no-explicit-any
    const curOrder = (cur as any)?.membership_plans?.sort_order ?? 0;
    if (curOrder >= tgt.sort_order) return json({ error: "not_an_upgrade" }, 400);
    const reference = "HC-" + crypto.randomUUID().replaceAll("-", "").slice(0, 16).toUpperCase();
    const { error: ie } = await db.from("payments").insert({ user_id: user.id, plan_id, reference, currency: price.currency, amount_minor: price.amount_minor });
    if (ie) return json({ error: "could_not_start" }, 500);
    const r = await fetch("https://api.paystack.co/transaction/initialize", {
      method: "POST", headers: { Authorization: `Bearer ${psk}`, "Content-Type": "application/json" },
      body: JSON.stringify({ email: user.email, amount: price.amount_minor, currency: price.currency, reference, callback_url: SITE + "/app.html", metadata: { user_id: user.id, plan_id } }),
    });
    const j = await r.json();
    if (!j.status) return json({ error: "provider_error" }, 502);
    return json({ authorization_url: j.data.authorization_url, reference });
  } catch (e) { console.error(e); return json({ error: "server_error" }, 500); }
});
