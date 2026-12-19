// Receives Paystack's server-to-server notifications. Checks the signature, then re-verifies with Paystack before settling.
// Deploy with "Verify JWT" turned OFF (Paystack cannot send a Supabase login token).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
Deno.serve(async (req) => {
  try {
    const psk = Deno.env.get("PAYSTACK_SECRET_KEY");
    if (!psk) return new Response("not configured", { status: 503 });
    const raw = await req.text();
    const sig = req.headers.get("x-paystack-signature") ?? "";
    const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(psk), { name: "HMAC", hash: "SHA-512" }, false, ["sign"]);
    const expected = hex(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(raw)));
    let diff = expected.length ^ sig.length;
    for (let i = 0; i < Math.min(expected.length, sig.length); i++) diff |= expected.charCodeAt(i) ^ sig.charCodeAt(i);
    if (diff !== 0) return new Response("invalid signature", { status: 401 });
    const evt = JSON.parse(raw);
    const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const reference: string | undefined = evt?.data?.reference;
    if (!reference) return new Response("ok");
    await db.from("webhook_events").upsert({ provider: "paystack", event: String(evt.event), reference, payload: evt }, { onConflict: "provider,event,reference", ignoreDuplicates: true });
    if (evt.event !== "charge.success") return new Response("ok");
    const r = await fetch(`https://api.paystack.co/transaction/verify/${encodeURIComponent(reference)}`, { headers: { Authorization: `Bearer ${psk}` } });
    const j = await r.json();
    if (!j.status || j.data.status !== "success") return new Response("not successful", { status: 200 });
    const { error } = await db.rpc("settle_payment", { p_reference: reference, p_amount_minor: j.data.amount, p_currency: j.data.currency, p_payload: j.data });
    if (error) { console.error(error); return new Response("error", { status: 500 }); }   // 500 makes Paystack retry
    return new Response("ok");
  } catch (e) { console.error(e); return new Response("error", { status: 500 }); }
});
