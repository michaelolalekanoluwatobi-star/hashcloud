// Called when the member returns from Paystack. Asks Paystack directly whether the payment succeeded, then settles it.
// The browser's "success" is never trusted: only Paystack's own answer counts.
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
    const { reference } = await req.json();
    const db = createClient(url, svc);
    const { data: pay } = await db.from("payments").select("reference").eq("reference", reference).eq("user_id", user.id).maybeSingle();
    if (!pay) return json({ error: "unknown_reference" }, 404);
    const r = await fetch(`https://api.paystack.co/transaction/verify/${encodeURIComponent(reference)}`, { headers: { Authorization: `Bearer ${psk}` } });
    const j = await r.json();
    if (!j.status) return json({ result: "verify_failed" }, 502);
    const d = j.data;
    if (d.status === "success") {
      const { data, error } = await db.rpc("settle_payment", { p_reference: reference, p_amount_minor: d.amount, p_currency: d.currency, p_payload: d });
      if (error) { console.error(error); return json({ error: "server_error" }, 500); }
      return json({ result: data });
    }
    if (["failed", "abandoned", "reversed"].includes(d.status)) { await db.rpc("mark_payment_failed", { p_reference: reference, p_payload: d }); return json({ result: "failed" }); }
    return json({ result: "pending" });
  } catch (e) { console.error(e); return json({ error: "server_error" }, 500); }
});
