import { adminClient, decryptSecret, env, hmacSha256, safeEqual } from "../_shared/mercadopago.ts";
function parts(value: string) { return Object.fromEntries(value.split(",").map((part) => { const [key, ...rest] = part.trim().split("="); return [key, rest.join("=")]; })); }
Deno.serve(async (request) => {
  if (request.method !== "POST") return new Response("Method not allowed", { status: 405 });
  try {
    const url = new URL(request.url); const dataId = url.searchParams.get("data.id") ?? url.searchParams.get("id") ?? "";
    const requestId = request.headers.get("x-request-id") ?? ""; const signature = parts(request.headers.get("x-signature") ?? "");
    const manifest = `${dataId ? `id:${dataId};` : ""}${requestId ? `request-id:${requestId};` : ""}${signature.ts ? `ts:${signature.ts};` : ""}`;
    if (!signature.v1 || !safeEqual(await hmacSha256(env("MP_WEBHOOK_SECRET"), manifest), signature.v1)) return new Response("Unauthorized", { status: 401 });
    const event = await request.json(); const eventId = String(event.id ?? `${event.type ?? "payment"}-${dataId}`); const service = adminClient();
    const { data: previous } = await service.from("payment_webhook_events").select("event_id").eq("provider", "mercado_pago").eq("event_id", eventId).maybeSingle();
    if (previous) return new Response("ok", { status: 200 });
    await service.from("payment_webhook_events").insert({ provider: "mercado_pago", event_id: eventId, event_type: String(event.type ?? "payment"), payload: { id: eventId, type: event.type, data: event.data, live_mode: event.live_mode } });
    if (event.type !== "payment" || !dataId) return new Response("ok", { status: 200 });
    const { data: account } = await service.from("workshop_payment_accounts").select("access_token_ciphertext").eq("provider_user_id", String(event.user_id ?? "")).eq("connection_status", "connected").maybeSingle();
    if (!account?.access_token_ciphertext) throw new Error("No se encontró la cuenta del vendedor.");
    const response = await fetch(`https://api.mercadopago.com/v1/payments/${encodeURIComponent(dataId)}`, { headers: { Authorization: `Bearer ${await decryptSecret(account.access_token_ciphertext)}` } });
    const payment = await response.json(); if (!response.ok || !payment.external_reference) throw new Error("No se pudo confirmar el pago con Mercado Pago.");
    await service.rpc("apply_mercadopago_payment", { p_external_reference: payment.external_reference, p_payment_id: String(payment.id), p_status: String(payment.status), p_status_detail: String(payment.status_detail ?? ""), p_payment_method_id: String(payment.payment_method_id ?? ""), p_payment_type_id: String(payment.payment_type_id ?? ""), p_preference_id: String(payment.preference_id ?? "") });
    await service.from("payment_webhook_events").update({ processed_at: new Date().toISOString() }).eq("provider", "mercado_pago").eq("event_id", eventId);
    return new Response("ok", { status: 200 });
  } catch (error) { console.error(error); return new Response("Webhook processing failed", { status: 500 }); }
});
