import { adminClient, authenticatedUser, env, jsonHeaders, randomUuid, sha256 } from "../_shared/mercadopago.ts";

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: jsonHeaders });
  try {
    const { user } = await authenticatedUser(request);
    const { workshop_id: workshopId, environment = "test" } = await request.json();
    if (typeof workshopId !== "string" || !workshopId) throw new Error("Taller inválido.");
    if (!["test", "production"].includes(environment)) throw new Error("Ambiente inválido.");
    const service = adminClient();
    const { data: member } = await service.from("workshop_members").select("role, status").eq("workshop_id", workshopId).eq("user_id", user.id).maybeSingle();
    if (!member || member.status !== "active" || !["owner", "admin"].includes(member.role)) throw new Error("No tienes permiso para vincular los pagos de este taller.");
    const state = randomUuid();
    await service.from("workshop_payment_accounts").upsert({ workshop_id: workshopId, provider: "mercado_pago", connection_status: "pending", environment, oauth_state_hash: await sha256(state), oauth_state_expires_at: new Date(Date.now() + 10 * 60 * 1000).toISOString(), updated_at: new Date().toISOString() });
    const redirectUri = env("MP_OAUTH_REDIRECT_URI");
    const url = new URL("https://auth.mercadopago.com/authorization");
    url.searchParams.set("client_id", env(environment === "production" ? "MP_PROD_CLIENT_ID" : "MP_TEST_CLIENT_ID"));
    url.searchParams.set("response_type", "code"); url.searchParams.set("platform_id", "mp"); url.searchParams.set("state", state); url.searchParams.set("redirect_uri", redirectUri);
    return Response.json({ authorization_url: url.toString() }, { headers: jsonHeaders });
  } catch (error) {
    return Response.json({ error: error instanceof Error ? error.message : "No se pudo iniciar la conexión." }, { status: 400, headers: jsonHeaders });
  }
});
