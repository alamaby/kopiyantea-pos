import { handleKeepAliveRequest } from './handler.ts';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const KEEP_ALIVE_SECRET = Deno.env.get('KEEP_ALIVE_SECRET') ?? '';

/// Publishable key (`sb_publishable_…`) — replacement for the legacy
/// `SUPABASE_ANON_KEY`. Supabase injects `SUPABASE_PUBLISHABLE_KEYS` as JSON
/// keyed by key name (e.g. `{"default": "sb_publishable_…"}`); older CLIs and
/// local setups may still provide the singular `SUPABASE_PUBLISHABLE_KEY` or
/// the legacy `SUPABASE_ANON_KEY`, so resolve in that priority order.
function resolvePublishableKey(): string {
  const plural = Deno.env.get('SUPABASE_PUBLISHABLE_KEYS') ?? '';
  if (plural !== '') {
    try {
      const parsed: unknown = JSON.parse(plural);
      if (typeof parsed === 'object' && parsed !== null && 'default' in parsed) {
        const key = (parsed as Record<string, unknown>)['default'];
        if (typeof key === 'string' && key !== '') return key;
      }
    } catch {
      // Fall through to the singular / legacy fallbacks below.
    }
  }
  return Deno.env.get('SUPABASE_PUBLISHABLE_KEY') ??
    Deno.env.get('SUPABASE_ANON_KEY') ?? '';
}

const SUPABASE_PUBLISHABLE_KEY = resolvePublishableKey();

Deno.serve((request) =>
  handleKeepAliveRequest(request, {
    supabaseUrl: SUPABASE_URL,
    publishableKey: SUPABASE_PUBLISHABLE_KEY,
    keepAliveSecret: KEEP_ALIVE_SECRET,
  })
);
