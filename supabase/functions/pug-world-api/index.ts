// Supabase Edge Function: supabase/functions/pug-world-api/index.ts
// Telegram initData is the user authentication credential. Never log or persist it.
import { createClient } from 'npm:@supabase/supabase-js@2.49.1';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Access-Control-Max-Age': '86400',
};
const jsonHeaders = { ...corsHeaders, 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' };
const MAX_BODY_BYTES = 24 * 1024;
const MAX_INIT_DATA_AGE_SECONDS = Number(Deno.env.get('TELEGRAM_INIT_DATA_MAX_AGE_SECONDS') || '86400');

function reply(status: number, body: Record<string, unknown>): Response {
  return new Response(JSON.stringify(body), { status, headers: jsonHeaders });
}
function hexToBytes(hex: string): Uint8Array {
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  return out;
}
function constantTimeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}
async function hmacSha256(keyBytes: Uint8Array, message: string): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey('raw', keyBytes, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message)));
}

/** Validate Telegram WebApp initData as documented by Telegram; reject duplicates,
 * stale/future auth dates, malformed user payloads, and invalid signatures. */
async function verifyTelegramInitData(initData: string, botToken: string): Promise<{ telegramId: number } | null> {
  if (!initData || initData.length > 16_000) return null;
  const params = new URLSearchParams(initData);
  const values = new Map<string, string>();
  for (const [key, value] of params.entries()) {
    if (values.has(key)) return null;
    values.set(key, value);
  }
  const receivedHash = values.get('hash');
  const authDateText = values.get('auth_date');
  const userText = values.get('user');
  if (!receivedHash || !/^[a-f0-9]{64}$/i.test(receivedHash) || !authDateText || !userText) return null;
  const authDate = Number(authDateText);
  const nowSeconds = Math.floor(Date.now() / 1000);
  if (!Number.isSafeInteger(authDate) || authDate > nowSeconds + 60 || nowSeconds - authDate > MAX_INIT_DATA_AGE_SECONDS) return null;

  let user: unknown;
  try { user = JSON.parse(userText); } catch { return null; }
  if (!user || typeof user !== 'object' || !('id' in user)) return null;
  const telegramId = Number((user as { id: unknown }).id);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0) return null;

  values.delete('hash');
  const dataCheckString = [...values.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([key, value]) => `${key}=${value}`)
    .join('\n');
  // Telegram derives the HMAC key as HMAC_SHA256(key="WebAppData", data=bot token).
  const secretKey = await hmacSha256(new TextEncoder().encode('WebAppData'), botToken);
  const expectedHash = await hmacSha256(secretKey, dataCheckString);
  if (!constantTimeEqual(expectedHash, hexToBytes(receivedHash))) return null;
  return { telegramId };
}

function asObject(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

Deno.serve(async (request: Request): Promise<Response> => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (request.method !== 'POST') return reply(405, { ok: false, code: 'method_not_allowed' });
  const contentType = request.headers.get('content-type') || '';
  if (!contentType.toLowerCase().includes('application/json')) return reply(415, { ok: false, code: 'json_required' });
  const contentLength = Number(request.headers.get('content-length') || '0');
  if (contentLength > MAX_BODY_BYTES) return reply(413, { ok: false, code: 'request_too_large' });

  let body: Record<string, unknown> | null;
  try {
    const raw = await request.text();
    if (new TextEncoder().encode(raw).byteLength > MAX_BODY_BYTES) return reply(413, { ok: false, code: 'request_too_large' });
    body = asObject(JSON.parse(raw));
  } catch { return reply(400, { ok: false, code: 'invalid_json' }); }
  if (!body || typeof body.initData !== 'string') return reply(401, { ok: false, code: 'telegram_auth_required' });

  const botToken = Deno.env.get('TELEGRAM_BOT_TOKEN');
  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!botToken || !supabaseUrl || !serviceRoleKey) {
    console.error('PUG WORLD API server configuration is incomplete');
    return reply(500, { ok: false, code: 'server_configuration_error' });
  }
  let identity: { telegramId: number } | null;
  try { identity = await verifyTelegramInitData(body.initData, botToken); }
  catch (error) {
    console.error('Telegram initData validation failed:', error instanceof Error ? error.message : 'unknown error');
    return reply(401, { ok: false, code: 'telegram_auth_invalid' });
  }
  if (!identity) return reply(401, { ok: false, code: 'telegram_auth_invalid_or_expired' });

  const action = body.action === undefined ? 'get_player' : body.action;
  if (action !== 'get_player' && action !== 'buy_business' && action !== 'upgrade_business') {
    return reply(400, { ok: false, code: 'invalid_action' });
  }
  let businessId: number | null = null;
  let requestId: string | null = null;
  if (action !== 'get_player') {
    if (!Number.isInteger(body.businessId) || Number(body.businessId) < 0 || Number(body.businessId) > 19) {
      return reply(400, { ok: false, code: 'invalid_business_id' });
    }
    businessId = Number(body.businessId);
    if (typeof body.requestId !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(body.requestId)) {
      return reply(400, { ok: false, code: 'idempotency_key_required' });
    }
    requestId = body.requestId;
  } else if (body.businessId !== undefined || body.requestId !== undefined) {
    return reply(400, { ok: false, code: 'unexpected_read_parameters' });
  }

  try {
    const supabase = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      global: { headers: { 'X-Client-Info': 'pug-world-api/3.2' } },
    });
    const { data, error } = await supabase.rpc('pug_world_execute', {
      p_telegram_id: identity.telegramId,
      p_action: action,
      p_business_id: businessId,
      p_request_id: requestId,
    });
    if (error) {
      console.error('PUG WORLD database operation failed:', error.code || 'database_error');
      return reply(500, { ok: false, code: 'database_operation_failed' });
    }
    const result = asObject(data);
    if (!result) return reply(500, { ok: false, code: 'invalid_database_response' });

    // Return the price/income catalog from the database, never accept economics
    // supplied by the browser. The browser may display this catalog in test builds.
    const { data: catalog, error: catalogError } = await supabase
      .from('pug_world_business_catalog')
      .select('business_id,slug,name,price,base_income,active')
      .eq('active', true)
      .order('business_id');
    if (catalogError) {
      console.error('PUG WORLD catalog read failed:', catalogError.code || 'catalog_error');
      return reply(500, { ok: false, code: 'catalog_read_failed' });
    }
    const failed = result.ok === false;
    const status = failed ? (result.code === 'insufficient_funds' ? 409 : 422) : 200;
    return reply(status, { ...result, catalog });
  } catch (error) {
    console.error('PUG WORLD API unexpected error:', error instanceof Error ? error.message : 'unknown error');
    return reply(500, { ok: false, code: 'internal_error' });
  }
});
