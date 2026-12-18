import { adminClient, authenticatedUser, decryptSecret, jsonHeaders, randomUuid } from "../_shared/mercadopago.ts";

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: jsonHeaders });
  if (request.method !== "POST") return new Response("Method not allowed", { status: 405, headers: jsonHeaders });
  let orderId: string | null = null;
  try {
    const { client, user } = await authenticatedUser(request);
    const payload = await request.json();
    const productId = String(payload.product_id ?? "");
    const quantity = Number(payload.quantity ?? 0);
    const idempotencyKey = String(payload.idempotency_key ?? randomUuid());
    if (!productId || !Number.isInteger(quantity) || quantity < 1) throw new Error("Producto o cantidad inválidos.");
    const { data: prepared, error: prepareError } = await client.rpc("prepare_mercadopago_order", { p_product_id: productId, p_quantity: quantity, p_idempotency_key: idempotencyKey });
    if (prepareError) throw new Error(prepareError.message);
    orderId = String(prepared.order_id);
    const service = adminClient();
    const { data: account } = await service.from("workshop_payment_accounts").select("connection_status, environment, access_token_ciphertext").eq("workshop_id", prepared.workshop_id).maybeSingle();
    if (!account || account.connection_status !== "connected" || !account.access_token_ciphertext) throw new Error("Este taller aún no ha vinculado Mercado Pago. No se realizó ningún cobro.");
    const mode = account.environment === "production" ? "production" : "test";
    if (mode === "production" && Deno.env.get("MP_PRODUCTION_ENABLED") !== "true") throw new Error("Los cobros reales están desactivados hasta recibir autorización de producción.");
    const appUrl = Deno.env.get("APP_URL") ?? "https://motomaster-avance-1.onrender.com";
    const response = await fetch("https://api.mercadopago.com/checkout/preferences", {
      method: "POST", headers: { Authorization: `Bearer ${await decryptSecret(account.access_token_ciphertext)}`, "Content-Type": "application/json", "X-Idempotency-Key": `pref-${prepared.external_reference}` },
      body: JSON.stringify({
        items: [{ id: prepared.product_id, title: prepared.title, quantity: prepared.quantity, unit_price: prepared.unit_price, currency_id: "COP" }],
        external_reference: prepared.external_reference,
        back_urls: { success: `${appUrl}/?payment=success&order=${orderId}`, pending: `${appUrl}/?payment=pending&order=${orderId}`, failure: `${appUrl}/?payment=failure&order=${orderId}` },
        auto_return: "approved", notification_url: `${Deno.env.get("SUPABASE_URL")}/functions/v1/mercadopago-webhook`,
        metadata: { moto_master_order_id: orderId, workshop_id: prepared.workshop_id, client_id: user.id },
      }),
    });
    const preference = await response.json();
    if (!response.ok || !preference?.id || !preference?.init_point) throw new Error(preference?.message ?? "Mercado Pago no pudo crear el Checkout.");
    await service.from("payments").update({ preference_id: preference.id, checkout_url: preference.init_point, raw_status: "preference_created", updated_at: new Date().toISOString() }).eq("order_id", orderId);
    return Response.json({ order_id: orderId, preference_id: preference.id, checkout_url: preference.init_point, environment: mode, status: "pending" }, { headers: jsonHeaders });
  } catch (error) {
    if (orderId) try { const { client } = await authenticatedUser(request); await client.rpc("cancel_mercadopago_order", { p_order_id: orderId }); } catch (_) {}
    return Response.json({ error: error instanceof Error ? error.message : "No se pudo iniciar el pago." }, { status: 400, headers: jsonHeaders });
  }
});
