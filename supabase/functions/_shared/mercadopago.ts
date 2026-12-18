import { createClient } from "npm:@supabase/supabase-js@2";

export const jsonHeaders = {
  "Content-Type": "application/json",
  "Access-Control-Allow-Origin": "https://motomaster-avance-1.onrender.com",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, idempotency-key",
};

export const env = (name: string) => {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Falta configurar el secreto ${name}.`);
  return value;
};

export const adminClient = () => createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false, autoRefreshToken: false } });

export async function authenticatedUser(request: Request) {
  const authorization = request.headers.get("authorization");
  if (!authorization?.startsWith("Bearer ")) throw new Error("Sesión requerida.");
  const client = createClient(env("SUPABASE_URL"), env("SUPABASE_ANON_KEY"), { global: { headers: { Authorization: authorization } }, auth: { persistSession: false, autoRefreshToken: false } });
  const { data, error } = await client.auth.getUser();
  if (error || !data.user) throw new Error("Sesión no válida.");
  return { client, user: data.user };
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const fromBase64 = (value: string) => Uint8Array.from(atob(value), (char) => char.charCodeAt(0));
const toBase64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
async function encryptionKey() {
  const raw = fromBase64(env("MP_TOKEN_ENCRYPTION_KEY"));
  if (raw.length !== 32) throw new Error("MP_TOKEN_ENCRYPTION_KEY debe tener 32 bytes en base64.");
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}
export async function encryptSecret(value: string) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const cipher = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await encryptionKey(), encoder.encode(value));
  return `${toBase64(iv)}.${toBase64(new Uint8Array(cipher))}`;
}
export async function decryptSecret(value: string) {
  const [iv64, cipher64] = value.split(".");
  if (!iv64 || !cipher64) throw new Error("Token protegido inválido.");
  const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: fromBase64(iv64) }, await encryptionKey(), fromBase64(cipher64));
  return decoder.decode(plain);
}
export const randomUuid = () => crypto.randomUUID();
export async function sha256(value: string) {
  const bytes = await crypto.subtle.digest("SHA-256", encoder.encode(value));
  return Array.from(new Uint8Array(bytes)).map((byte) => byte.toString(16).padStart(2, "0")).join("");
}
export async function hmacSha256(secret: string, value: string) {
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const bytes = await crypto.subtle.sign("HMAC", key, encoder.encode(value));
  return Array.from(new Uint8Array(bytes)).map((byte) => byte.toString(16).padStart(2, "0")).join("");
}
export function safeEqual(a: string, b: string) {
  if (a.length !== b.length) return false;
  let result = 0; for (let i = 0; i < a.length; i += 1) result |= a.charCodeAt(i) ^ b.charCodeAt(i); return result === 0;
}
