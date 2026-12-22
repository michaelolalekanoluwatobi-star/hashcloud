// Fetches current USD prices and stores them for quoting. Signed-in members call this just before creating an order.
// Provider: CoinGecko public price API. Check their terms; set COINGECKO_API_KEY if your plan gives you a demo key.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
const SITE = Deno.env.get("SITE_URL") ?? "https://hashcloud.pages.dev";
const cors = { "Access-Control-Allow-Origin": SITE, "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const IDS: Record<string, string> = { BTC: "bitcoin", ETH: "ethereum", SOL: "solana", USDT: "tether" };
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const uc = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: { user } } = await uc.auth.getUser();
    if (!user) return json({ error: "not_signed_in" }, 401);
    const db = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const { data: recent } = await db.from("exchange_rates").select("id").gt("fetched_at", new Date(Date.now() - 60_000).toISOString()).limit(1);
    if (recent?.length) return json({ ok: true, cached: true });                 // at most one provider call per minute
    const key = Deno.env.get("COINGECKO_API_KEY");
    const r = await fetch(`https://api.coingecko.com/api/v3/simple/price?ids=${Object.values(IDS).join(",")}&vs_currencies=usd`, { headers: key ? { "x-cg-demo-api-key": key } : {} });
    if (!r.ok) return json({ error: "rate_provider_error" }, 502);
    const p = await r.json();
    const rows = Object.entries(IDS).map(([asset, id]) => ({ asset, usd_price: Number(p?.[id]?.usd), provider: "coingecko" }));
    // refuse nonsense: every price must be a positive number and USDT must be close to one dollar
    if (rows.some((x) => !Number.isFinite(x.usd_price) || x.usd_price <= 0) || Math.abs(rows.find((x) => x.asset === "USDT")!.usd_price - 1) > 0.03) return json({ error: "rate_rejected" }, 502);
    const { error } = await db.from("exchange_rates").insert(rows);
    if (error) return json({ error: "server_error" }, 500);
    return json({ ok: true });
  } catch (e) { console.error(e); return json({ error: "server_error" }, 500); }
});
