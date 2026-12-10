import {
  handleKeepAliveRequest,
  type KeepAliveConfig,
  timingSafeEqualString,
} from './handler.ts';

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) {
    throw new Error(`Assertion failed: ${message}`);
  }
}

function assertEqual<T>(actual: T, expected: T, message: string): void {
  if (actual !== expected) {
    throw new Error(
      `Assertion failed: ${message} (expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)})`,
    );
  }
}

const TEST_SECRET = 'test-keep-alive-secret-0123456789abcdef';
const TEST_CONFIG: KeepAliveConfig = {
  supabaseUrl: 'https://example.supabase.co',
  publishableKey: 'sb_publishable_test_key',
  keepAliveSecret: TEST_SECRET,
};

Deno.test('1. rejects non-POST methods (GET, OPTIONS) with 405 and no wildcard CORS header', async () => {
  for (const method of ['GET', 'OPTIONS']) {
    const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
      method,
      headers: { 'x-keep-alive-secret': TEST_SECRET },
    });

    const res = await handleKeepAliveRequest(req, TEST_CONFIG);
    assertEqual(res.status, 405, `${method} status should be 405`);
    assertEqual(
      res.headers.get('access-control-allow-origin'),
      null,
      `${method} must not emit Access-Control-Allow-Origin`,
    );
    assertEqual(
      res.headers.get('cache-control'),
      'no-store',
      `${method} should set cache-control: no-store`,
    );

    const body = await res.json();
    assertEqual(body.ok, false, `${method} body.ok should be false`);
    assertEqual(body.error, 'Method not allowed', `${method} error message`);
  }
});

Deno.test('2. fails closed with 500 when keepAliveSecret is empty', async () => {
  const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
    method: 'POST',
    headers: { 'x-keep-alive-secret': '' },
  });

  const res = await handleKeepAliveRequest(req, {
    ...TEST_CONFIG,
    keepAliveSecret: '',
  });

  assertEqual(res.status, 500, 'status should be 500 when secret is unconfigured');
  const body = await res.json();
  assertEqual(body.ok, false, 'body.ok should be false');
  assertEqual(
    body.error,
    'Keep-alive secret is not configured',
    'error message should indicate missing secret',
  );
});

Deno.test('3. returns 401 when x-keep-alive-secret is missing or wrong even with Authorization header', async () => {
  const cases: Array<{ name: string; headers: Record<string, string> }> = [
    { name: 'missing header', headers: { Authorization: 'Bearer some-token' } },
    {
      name: 'wrong secret',
      headers: {
        Authorization: 'Bearer some-token',
        'x-keep-alive-secret': 'wrong-secret',
      },
    },
  ];

  for (const testCase of cases) {
    const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
      method: 'POST',
      headers: testCase.headers,
    });

    const res = await handleKeepAliveRequest(req, TEST_CONFIG);
    assertEqual(res.status, 401, `${testCase.name} should return 401`);
    const body = await res.json();
    assertEqual(body.ok, false, `${testCase.name} body.ok should be false`);
    assertEqual(body.error, 'Unauthorized', `${testCase.name} error should be Unauthorized`);
  }
});

Deno.test('4. returns 200 ok:true, strips upstream bodies, and probes /rest/v1/ with HEAD', async () => {
  const secretOpenApiSnippet = 'SUPER_SECRET_OPENAPI_TABLE_CUSTOMERS_PII';
  const calls: Array<{ url: string; method: string }> = [];

  const stubFetch: typeof fetch = (input, init) => {
    const url = typeof input === 'string'
      ? input
      : input instanceof URL
      ? input.toString()
      : input.url;
    const method = init?.method ?? 'GET';
    calls.push({ url, method });

    return Promise.resolve(
      new Response(
        JSON.stringify({
          openapi: '3.0.0',
          leak: secretOpenApiSnippet,
          buckets: ['private-receipts'],
        }),
        {
          status: 200,
          headers: { 'content-type': 'application/json' },
        },
      ),
    );
  };

  const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
    method: 'POST',
    headers: { 'x-keep-alive-secret': TEST_SECRET },
  });

  const res = await handleKeepAliveRequest(req, {
    ...TEST_CONFIG,
    fetchFn: stubFetch,
  });

  assertEqual(res.status, 200, 'healthy probe should return 200');
  assertEqual(
    res.headers.get('access-control-allow-origin'),
    null,
    'must not emit Access-Control-Allow-Origin',
  );
  assertEqual(res.headers.get('cache-control'), 'no-store', 'must set no-store');

  const rawText = await res.text();
  assert(
    !rawText.includes(secretOpenApiSnippet),
    'response must not contain upstream OpenAPI body',
  );
  assert(
    !rawText.includes('private-receipts'),
    'response must not contain upstream storage bucket metadata',
  );

  const json = JSON.parse(rawText);
  assertEqual(json.ok, true, 'json.ok should be true');
  assert(typeof json.checked_at === 'string', 'checked_at should be ISO string');
  assert(typeof json.total_ms === 'number', 'total_ms should be number');

  for (const key of ['auth', 'rest', 'database', 'storage'] as const) {
    assert(key in json.checks, `checks.${key} must exist`);
    assertEqual(json.checks[key].ok, true, `checks.${key}.ok should be true`);
    assertEqual(json.checks[key].status, 200, `checks.${key}.status should be 200`);
    assert(!('body' in json.checks[key]), `checks.${key} must omit body`);
  }

  const restCall = calls.find((c) => c.url === 'https://example.supabase.co/rest/v1/');
  assert(restCall !== undefined, 'rest probe should have been called');
  assertEqual(restCall.method, 'HEAD', 'rest probe must use HEAD');
});

Deno.test('5. returns 503 with ok:false when database probe returns 500, still omitting body', async () => {
  const internalDbError = 'FATAL: password authentication failed for internal_role';
  const stubFetch: typeof fetch = (input) => {
    const url = typeof input === 'string'
      ? input
      : input instanceof URL
      ? input.toString()
      : input.url;

    if (url.endsWith('/rpc/keep_alive_ping')) {
      return Promise.resolve(new Response(internalDbError, { status: 500 }));
    }
    return Promise.resolve(new Response('{"ok":true}', { status: 200 }));
  };

  const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
    method: 'POST',
    headers: { 'x-keep-alive-secret': TEST_SECRET },
  });

  const res = await handleKeepAliveRequest(req, {
    ...TEST_CONFIG,
    fetchFn: stubFetch,
  });

  assertEqual(res.status, 503, 'unhealthy database probe should return 503');
  const rawText = await res.text();
  assert(
    !rawText.includes(internalDbError),
    'response must not leak internal database error body',
  );

  const json = JSON.parse(rawText);
  assertEqual(json.ok, false, 'json.ok should be false');
  assertEqual(json.checks.database.ok, false, 'checks.database.ok should be false');
  assertEqual(json.checks.database.status, 500, 'checks.database.status should be 500');
  assert(!('body' in json.checks.database), 'checks.database must omit body');
});

Deno.test('6. returns 503 with sanitized network_error when fetchFn throws', async () => {
  const internalTransportError = 'tcp connect error: internal-host.local:5432 refused';
  const stubFetch: typeof fetch = (input) => {
    const url = typeof input === 'string'
      ? input
      : input instanceof URL
      ? input.toString()
      : input.url;

    if (url.endsWith('/auth/v1/health')) {
      return Promise.reject(new Error(internalTransportError));
    }
    return Promise.resolve(new Response(null, { status: 200 }));
  };

  const req = new Request('https://example.supabase.co/functions/v1/keep-alive', {
    method: 'POST',
    headers: { 'x-keep-alive-secret': TEST_SECRET },
  });

  const res = await handleKeepAliveRequest(req, {
    ...TEST_CONFIG,
    fetchFn: stubFetch,
  });

  assertEqual(res.status, 503, 'throwing fetch should return 503');
  const rawText = await res.text();
  assert(
    !rawText.includes(internalTransportError),
    'response must not echo thrown transport error message',
  );

  const json = JSON.parse(rawText);
  assertEqual(json.ok, false, 'json.ok should be false');
  assertEqual(json.checks.auth.ok, false, 'checks.auth.ok should be false');
  assertEqual(
    json.checks.auth.error,
    'network_error',
    'checks.auth.error should be fixed network_error token',
  );
});

Deno.test('7. timingSafeEqualString compares equal strings, different lengths, and single-char mismatch', () => {
  assertEqual(timingSafeEqualString('abc123', 'abc123'), true, 'identical ASCII strings');
  assertEqual(timingSafeEqualString('', ''), true, 'empty strings');
  assertEqual(timingSafeEqualString('abc123', 'abc124'), false, 'single-char mismatch at end');
  assertEqual(timingSafeEqualString('abc123', 'xbc123'), false, 'single-char mismatch at start');
  assertEqual(timingSafeEqualString('abc123', 'abc1234'), false, 'different lengths (longer second)');
  assertEqual(timingSafeEqualString('abc1234', 'abc123'), false, 'different lengths (longer first)');
  assertEqual(timingSafeEqualString('secret', ''), false, 'non-empty vs empty');
});
