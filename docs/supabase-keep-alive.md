# Supabase Keep-Alive

The production and development Supabase free-tier projects are kept active by
GitHub Actions workflows:

- `.github/workflows/supabase-ping.yml`
- `.github/workflows/supabase-ping-dev.yml`

The workflows call the `keep-alive` Edge Function. The function checks Auth,
PostgREST, Storage, and the `keep_alive_ping` RPC. The RPC performs a real
Postgres query so Supabase activity detection sees database activity, not only
gateway health checks.

## Components

- `supabase/migrations/20260702000000_keep_alive_rpc.sql` creates
  `public.keep_alive_ping()`.
- `supabase/functions/keep-alive/index.ts` and
  `supabase/functions/keep-alive/handler.ts` expose the Edge Function probe
  authenticated via the `x-keep-alive-secret` header without returning raw
  upstream response bodies.
- `supabase/config.toml` disables JWT verification only for `keep-alive` because
  GitHub Actions authenticates with the opaque `KEEP_ALIVE_SECRET` shared secret
  rather than a user JWT.
- The workflows call Supabase Management API restore when raw auth health looks
  paused or unreachable.

## Required GitHub Secrets

Production workflow:

- `SUPABASE_URL`
- `SUPABASE_PUBLISHABLE_KEY`
- `SUPABASE_PROJECT_REF`
- `SUPABASE_PAT`
- `KEEP_ALIVE_SECRET`

Development workflow:

- `SUPABASE_DEV_URL`
- `SUPABASE_DEV_PUBLISHABLE_KEY`
- `SUPABASE_DEV_PROJECT_REF`
- `SUPABASE_DEV_PAT`
- `KEEP_ALIVE_DEV_SECRET`

`KEEP_ALIVE_SECRET` (production) and `KEEP_ALIVE_DEV_SECRET` (development) are
separate random shared secrets (for example 32-byte hex values) sent in the
`x-keep-alive-secret` request header. Each must match the `KEEP_ALIVE_SECRET`
Edge Function secret configured in its respective Supabase project.

`SUPABASE_PROJECT_REF` is the project ref from the dashboard URL:
`https://supabase.com/dashboard/project/<project-ref>`.

`SUPABASE_PAT` is a Supabase personal access token from:
`https://supabase.com/dashboard/account/tokens`.

## Deployment

Configure the shared secret in **both** Supabase Edge Functions Secrets and
GitHub Actions Secrets **before** deploying `keep-alive`. The function fails
closed (HTTP 500) if `KEEP_ALIVE_SECRET` is unset, and rejects unauthenticated
requests with HTTP 401.

1. Apply the migration to both projects:

```powershell
& "scripts/supabase-with-token.ps1" db push --project-ref <prod-project-ref>
& "scripts/supabase-with-token.ps1" db push --project-ref <dev-project-ref>
```

2. Generate a distinct random 32-byte hex secret for production and another for
   development, then set `KEEP_ALIVE_SECRET` in Supabase Edge Functions Secrets
   for each project:

```powershell
& "scripts/supabase-with-token.ps1" secrets set KEEP_ALIVE_SECRET=<prod-keep-alive-secret-placeholder> --project-ref <prod-project-ref>
& "scripts/supabase-with-token.ps1" secrets set KEEP_ALIVE_SECRET=<dev-keep-alive-secret-placeholder> --project-ref <dev-project-ref>
```

3. Set `KEEP_ALIVE_SECRET` (prod) and `KEEP_ALIVE_DEV_SECRET` (dev) in GitHub
   Actions repository secrets (`Settings -> Secrets and variables -> Actions`).

4. Deploy the Edge Function to both projects:

```powershell
& "scripts/supabase-with-token.ps1" functions deploy keep-alive --project-ref <prod-project-ref>
& "scripts/supabase-with-token.ps1" functions deploy keep-alive --project-ref <dev-project-ref>
```

The platform injects `SUPABASE_URL` and `SUPABASE_PUBLISHABLE_KEYS`
(JSON, keyed by key name) into the function environment — no manual secret
wiring needed. Confirm they exist under Edge Functions → Secrets if the
function reports them missing.

If using the Supabase dashboard instead of CLI, run the migration SQL in SQL
Editor and add `KEEP_ALIVE_SECRET` under Edge Functions → Secrets for each
project, then deploy the function with the CLI.

## Manual Verification

Test the RPC directly:

```bash
curl -X POST "$SUPABASE_URL/rest/v1/rpc/keep_alive_ping" \
  -H "apikey: $SUPABASE_PUBLISHABLE_KEY" \
  -H "Content-Type: application/json" \
  -d '{}'
```

Test the Edge Function:

```bash
curl -X POST "$SUPABASE_URL/functions/v1/keep-alive" \
  -H "x-keep-alive-secret: $KEEP_ALIVE_SECRET"
```

Expected result: HTTP 200 with `ok: true` and `checks.database.status` in the
2xx range (without upstream `body` payloads).

## Troubleshooting

- If the workflow fails with `keep-alive Edge Function failed`, check that the
  function was deployed, `supabase/config.toml` includes `verify_jwt = false`,
  and `KEEP_ALIVE_SECRET` in Supabase Edge Functions Secrets matches
  `KEEP_ALIVE_SECRET` (prod) or `KEEP_ALIVE_DEV_SECRET` (dev) in GitHub Secrets.
- HTTP 401 indicates a missing or mismatched `x-keep-alive-secret` header;
  HTTP 500 with `Keep-alive secret is not configured` indicates
  `KEEP_ALIVE_SECRET` is unset in Supabase Edge Functions Secrets.
- If `checks.database.status` is 404, apply the migration that creates
  `keep_alive_ping`.
- If auto-unpause fails, rotate or recreate the Supabase PAT and verify the
  project ref secret.
