// ═══════════════════════════════════════════════════════════════════════════
//  NAVA PEACE · Edge Function: nava-action
//
//  The ONLY way the app writes votes, referrals and wallets.
//  Identity comes from the Telegram initData signature, never from the request body:
//    1. verify the HMAC-SHA256 signature of initData (bot token)
//    2. take the Telegram user id from the SIGNED payload
//    3. call a SECURITY DEFINER SQL function with that id (service role)
//  There is no dev mode and no way to pass a uid. Missing configuration = refuse.
//
//  POST { action, initData, ...payload }
//    vote          { country, age, gender, proposed_code, referred_by, ts }
//    set_referrer  { code }
//    update_profile { country, age, gender }
//    set_wallet    { address, type }
//    clear_wallet  {}
//
//  Deploy:  supabase functions deploy nava-action     (JWT verification stays ON:
//           the app already sends its anon key as Bearer, like daily-claim)
// ═══════════════════════════════════════════════════════════════════════════

const SUPA_URL    = Deno.env.get('SUPABASE_URL')              ?? '';
const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const BOT_TOKEN   = Deno.env.get('TELEGRAM_BOT_TOKEN')        ?? '';

const MAX_AUTH_AGE_S = 86400;   // initData accepted for 24h, like daily-claim (mini-app sessions stay open)
const MAX_FUTURE_S   = 300;

const ALLOWED_ORIGINS = [
  'https://nava-peace.app',
  'https://nava-peace.world',
  'https://navapeace-web.david-dancingelephant.workers.dev',
];

function corsHeaders(req: Request): Record<string, string> {
  const origin  = req.headers.get('origin') ?? '';
  const allowed = ALLOWED_ORIGINS.includes(origin) ? origin : ALLOWED_ORIGINS[0];
  return {
    'Access-Control-Allow-Origin':  allowed,
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Vary': 'Origin',
  };
}

function json(data: unknown, status = 200, cors: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...cors, 'Content-Type': 'application/json' },
  });
}

// ── Telegram initData validation ────────────────────────────────────────────
async function verifyInitData(initData: string, botToken: string): Promise<{ valid: boolean; userId?: number }> {
  try {
    const params = new URLSearchParams(initData);
    const hash   = params.get('hash');
    if (!hash) return { valid: false };

    const authDate = parseInt(params.get('auth_date') ?? '0', 10);
    const now = Math.floor(Date.now() / 1000);
    if (!authDate || now - authDate > MAX_AUTH_AGE_S || authDate - now > MAX_FUTURE_S) return { valid: false };

    params.delete('hash');
    const dataCheckString = [...params.entries()]
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([k, v]) => `${k}=${v}`)
      .join('\n');

    const enc     = new TextEncoder();
    const baseKey = await crypto.subtle.importKey('raw', enc.encode('WebAppData'), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const secret  = await crypto.subtle.sign('HMAC', baseKey, enc.encode(botToken));
    const sigKey  = await crypto.subtle.importKey('raw', secret, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const sig     = await crypto.subtle.sign('HMAC', sigKey, enc.encode(dataCheckString));
    const computed = Array.from(new Uint8Array(sig)).map((b) => b.toString(16).padStart(2, '0')).join('');

    // constant-time comparison
    const a = enc.encode(computed);
    const b = enc.encode(hash);
    if (a.length !== b.length) return { valid: false };
    let diff = 0;
    for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
    if (diff !== 0) return { valid: false };

    const userJson = params.get('user');
    const userId   = userJson ? Number((JSON.parse(userJson) as { id?: unknown }).id) : NaN;
    if (!Number.isSafeInteger(userId) || userId <= 0) return { valid: false };
    return { valid: true, userId };
  } catch {
    return { valid: false };
  }
}

// ── Input cleaning (the SQL functions validate again) ───────────────────────
function str(v: unknown, max: number): string | null {
  if (typeof v !== 'string') return null;
  const s = v.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, max);
  return s === '' ? null : s;
}

function intOrNull(v: unknown): number | null {
  const n = typeof v === 'number' ? v : typeof v === 'string' ? Number(v) : NaN;
  return Number.isInteger(n) ? n : null;
}

function isoOrNull(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  const t = Date.parse(v);
  return Number.isNaN(t) ? null : new Date(t).toISOString();
}

// ── Call a SQL function with the service role ───────────────────────────────
async function rpc(name: string, args: Record<string, unknown>): Promise<{ ok: boolean; data: unknown }> {
  const res = await fetch(`${SUPA_URL}/rest/v1/rpc/${name}`, {
    method: 'POST',
    headers: {
      apikey:         SERVICE_KEY,
      Authorization:  `Bearer ${SERVICE_KEY}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(args),
  });
  if (!res.ok) {
    console.error(`rpc ${name} failed: HTTP ${res.status}`);
    return { ok: false, data: null };
  }
  return { ok: true, data: await res.json() };
}

Deno.serve(async (req: Request) => {
  const CORS = corsHeaders(req);
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS });
  if (req.method !== 'POST')    return json({ error: 'POST required' }, 405, CORS);

  // fail closed: no configuration, no service
  if (!BOT_TOKEN || !SUPA_URL || !SERVICE_KEY) return json({ error: 'Server misconfigured' }, 500, CORS);

  let body: Record<string, unknown>;
  try { body = await req.json(); }
  catch { return json({ error: 'Invalid JSON' }, 400, CORS); }

  const action   = typeof body.action === 'string' ? body.action : '';
  const initData = typeof body.initData === 'string' ? body.initData : '';
  if (initData.length < 10 || initData.length > 4096) return json({ error: 'initData required' }, 401, CORS);

  const { valid, userId } = await verifyInitData(initData, BOT_TOKEN);
  if (!valid || !userId) return json({ error: 'Invalid initData' }, 401, CORS);

  try {
    if (action === 'vote') {
      // The invitation code also travels inside the SIGNED initData (start_param = the code in the
      // t.me/NavaPeaceBot/app?startapp=CODE link). The browser copy can be lost between pages, so
      // the signed one is the fallback and a second chance: it cannot be forged by the client.
      const startParam = str(new URLSearchParams(initData).get('start_param'), 20);
      const clientRef  = str(body.referred_by, 20);
      const r = await rpc('nava_register_vote', {
        p_telegram_id:   userId,
        p_country:       str(body.country, 60),
        p_age:           intOrNull(body.age),
        p_gender:        str(body.gender, 30),
        p_proposed_code: str(body.proposed_code, 12),
        p_referred_by:   clientRef ?? startParam,
        p_ts:            isoOrNull(body.ts),
      });
      if (!r.ok) return json({ error: 'Action failed' }, 500, CORS);

      let status = (r.data as Record<string, unknown> | null)?.referral_status ?? null;
      // first code was refused (unknown, malformed) but the signed link carries another one: try it
      if (startParam && clientRef && startParam !== clientRef && status !== 'credited' && status !== 'already_referred') {
        const r2 = await rpc('nava_set_referrer', { p_telegram_id: userId, p_code: startParam });
        const st2 = (r2.data as Record<string, unknown> | null)?.status;
        if (r2.ok && st2) {
          status = st2;
          if (r.data && typeof r.data === 'object') (r.data as Record<string, unknown>).referral_status = st2;
        }
      }
      // diagnostic line, no identity and no code: what reached the server and what it decided
      console.log(JSON.stringify({ evt: 'vote', client_ref: !!clientRef, start_param: !!startParam, referral_status: status }));
      return json(r.data, 200, CORS);
    }

    if (action === 'set_referrer') {
      const code = str(body.code, 20);
      if (!code) return json({ status: 'invalid_code' }, 400, CORS);
      const r = await rpc('nava_set_referrer', { p_telegram_id: userId, p_code: code });
      console.log(JSON.stringify({ evt: 'set_referrer', status: (r.data as Record<string, unknown> | null)?.status ?? null }));
      return r.ok ? json(r.data, 200, CORS) : json({ error: 'Action failed' }, 500, CORS);
    }

    if (action === 'update_profile') {
      const r = await rpc('nava_update_profile', {
        p_telegram_id: userId, p_country: str(body.country, 60), p_age: intOrNull(body.age), p_gender: str(body.gender, 30),
      });
      return r.ok ? json(r.data, 200, CORS) : json({ error: 'Action failed' }, 500, CORS);
    }

    if (action === 'set_wallet') {
      const address = str(body.address, 64);
      if (!address || !/^[1-9A-HJ-NP-Za-km-z]{32,44}$/.test(address)) return json({ status: 'invalid_address' }, 400, CORS);
      const r = await rpc('nava_set_tge_wallet', {
        p_telegram_id: userId, p_address: address, p_type: str(body.type, 30),
      });
      return r.ok ? json(r.data, 200, CORS) : json({ error: 'Action failed' }, 500, CORS);
    }

    if (action === 'clear_wallet') {
      const r = await rpc('nava_clear_tge_wallet', { p_telegram_id: userId });
      return r.ok ? json(r.data, 200, CORS) : json({ error: 'Action failed' }, 500, CORS);
    }
  } catch (e) {
    console.error('nava-action error:', (e as Error).message);
    return json({ error: 'Action failed' }, 500, CORS);
  }

  return json({ error: 'Unknown action' }, 400, CORS);
});
