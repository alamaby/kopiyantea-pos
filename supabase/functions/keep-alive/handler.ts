const textEncoder = new TextEncoder();

const JSON_HEADERS: Record<string, string> = {
  'content-type': 'application/json',
  'cache-control': 'no-store',
};

export type KeepAliveConfig = {
  supabaseUrl: string;
  publishableKey: string;
  keepAliveSecret: string;
  fetchFn?: typeof fetch;
};

// Intentionally omits upstream response `body` so health probes cannot expose
// PostgREST OpenAPI schemas, Storage bucket metadata, or internal error text.
export type ProbeResult = {
  label: string;
  status?: number;
  ms: number;
  ok: boolean;
  error?: string;
};

/**
 * Compares two UTF-8 strings in constant time over the longer input so callers
 * cannot infer secret prefix matches or exact secret length from timing.
 */
export function timingSafeEqualString(a: string, b: string): boolean {
  const aBytes = textEncoder.encode(a);
  const bBytes = textEncoder.encode(b);
  const maxLen = Math.max(aBytes.length, bBytes.length);
  let diff = aBytes.length ^ bBytes.length;

  for (let i = 0; i < maxLen; i++) {
    diff |= (aBytes[i] ?? 0) ^ (bBytes[i] ?? 0);
  }

  return diff === 0 && aBytes.length === bBytes.length;
}

function jsonResponse(payload: unknown, status: number): Response {
  return new Response(JSON.stringify(payload, null, 2), {
    status,
    headers: JSON_HEADERS,
  });
}

async function probe(
  fetchFn: typeof fetch,
  label: string,
  url: string,
  init: RequestInit,
  isHealthyStatus: (status: number) => boolean = (status) => status < 500,
): Promise<ProbeResult> {
  const startedAt = Date.now();

  try {
    const response = await fetchFn(url, init);
    const ms = Date.now() - startedAt;

    // Cancel the unread body stream to release Deno fetch resources without
    // deserializing or forwarding upstream payloads to the caller.
    await response.body?.cancel();

    return {
      label,
      status: response.status,
      ms,
      ok: isHealthyStatus(response.status),
    };
  } catch {
    // Return a fixed error code so internal URLs or transport error details
    // are never leaked in responses.
    return {
      label,
      ms: Date.now() - startedAt,
      ok: false,
      error: 'network_error',
    };
  }
}

export async function handleKeepAliveRequest(
  request: Request,
  config: KeepAliveConfig,
): Promise<Response> {
  // Server-to-server workflow endpoint: reject non-POST requests (including
  // browser CORS preflight OPTIONS) without emitting wildcard CORS headers.
  if (request.method !== 'POST') {
    return jsonResponse({ ok: false, error: 'Method not allowed' }, 405);
  }

  // Because `verify_jwt = false` in `supabase/config.toml`, fail closed if the
  // shared secret is not configured rather than leaving the endpoint public.
  if (config.keepAliveSecret.length === 0) {
    return jsonResponse(
      { ok: false, error: 'Keep-alive secret is not configured' },
      500,
    );
  }

  // Authenticate scheduled workflow callers via a shared opaque secret header
  // instead of a user JWT so unauthenticated internet traffic cannot trigger
  // repeated upstream probes.
  const providedSecret = request.headers.get('x-keep-alive-secret') ?? '';
  if (!timingSafeEqualString(providedSecret, config.keepAliveSecret)) {
    return jsonResponse({ ok: false, error: 'Unauthorized' }, 401);
  }

  if (config.supabaseUrl.length === 0 || config.publishableKey.length === 0) {
    return jsonResponse(
      { ok: false, error: 'Supabase environment is not configured' },
      500,
    );
  }

  const fetchFn = config.fetchFn ?? fetch;
  const startedAt = Date.now();
  // New API keys are opaque (not JWTs) — send only on the `apikey` header,
  // never on `Authorization: Bearer`.
  const baseHeaders = { apikey: config.publishableKey };

  const auth = await probe(fetchFn, 'auth', `${config.supabaseUrl}/auth/v1/health`, {
    headers: baseHeaders,
  });

  // Use HEAD so PostgREST confirms availability without generating the full
  // OpenAPI schema document.
  const rest = await probe(fetchFn, 'postgrest', `${config.supabaseUrl}/rest/v1/`, {
    method: 'HEAD',
    headers: baseHeaders,
  });

  const database = await probe(
    fetchFn,
    'database',
    `${config.supabaseUrl}/rest/v1/rpc/keep_alive_ping`,
    {
      method: 'POST',
      headers: {
        ...baseHeaders,
        'content-type': 'application/json',
      },
      body: '{}',
    },
    (status) => status >= 200 && status < 300,
  );

  const storage = await probe(
    fetchFn,
    'storage',
    `${config.supabaseUrl}/storage/v1/bucket`,
    {
      headers: baseHeaders,
    },
  );

  const checks = { auth, rest, database, storage };
  const ok = Object.values(checks).every((check) => check.ok);

  return jsonResponse(
    {
      ok,
      checked_at: new Date().toISOString(),
      total_ms: Date.now() - startedAt,
      checks,
    },
    ok ? 200 : 503,
  );
}
