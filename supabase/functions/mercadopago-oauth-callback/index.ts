import { adminClient, encryptSecret, env, sha256 } from "../_shared/mercadopago.ts";

Deno.serve(async (request) => {
  const url = new URL(request.url); const code = url.searchParams.get("code"); const state = url.searchParams.get("state");
  const appUrl = Deno.env.get("APP_URL") ?? "https://motomaster-avance-1.onrender.com";
  const redirect = (result: string) => Response.redirect(`${appUrl}/?mercado_pago=${result}`, 302);
  try {
    if (!code || !state) return redirect("denied");
    const service = adminClient(); const stateHash = await sha256(state);
    const { data: account } = await service.from("workshop_payment_accounts").select("workshop_id, environment, oauth_state_expires_at").eq("oauth_state_hash", stateHash).maybeSingle();
    if (!account || !account.oauth_state_expires_at || new Date(account.oauth_state_expires_at) < new Date()) return redirect("expired");
    const test = account.environment !== "production";
    const body = new URLSearchParams({ grant_type: "authorization_code", client_id: env(test ? "MP_TEST_CLIENT_ID" : "MP_PROD_CLIENT_ID"), client_secret: env(test ? "MP_TEST_CLIENT_SECRET" : "MP_PROD_CLIENT_SECRET"), code, redirect_uri: env("MP_OAUTH_REDIRECT_URI") });
    if (test) body.set("test_token", "true");
    const response = await fetch("https://api.mercadopago.com/oauth/token", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body });
    const token = await response.json(); if (!response.ok || !token.access_token || !token.user_id) throw new Error("Mercado Pago no autorizó la cuenta.");
    await service.from("workshop_payment_accounts").update({ provider_user_id: String(token.user_id), access_token_ciphertext: await encryptSecret(token.access_token), refresh_token_ciphertext: token.refresh_token ? await encryptSecret(token.refresh_token) : null, token_expires_at: new Date(Date.now() + Number(token.expires_in ?? 0) * 1000).toISOString(), connection_status: "connected", connected_at: new Date().toISOString(), oauth_state_hash: null, oauth_state_expires_at: null, updated_at: new Date().toISOString() }).eq("workshop_id", account.workshop_id);
    return redirect("connected");
  } catch (error) { console.error(error); return redirect("error"); }
});
