/**
 * Shared Supabase Browser Configuration & Helpers
 * -----------------------------------------------
 * Uses the project's public URL and publishable key only.
 * Secret / service_role keys are NEVER shipped to the browser.
 */

export const SUPABASE_URL = 'https://wbluqffycwfwenjmmjkf.supabase.co';
export const SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_lGBGvpSTZO45r5pH6kkcBw_khM7tdOI';

let clientPromise = null;

async function loadSupabaseCreateClient() {
  if (typeof window !== 'undefined' && window.supabase?.createClient) {
    return window.supabase.createClient;
  }

  const esmUrls = [
    'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm',
    'https://esm.sh/@supabase/supabase-js@2'
  ];

  for (const url of esmUrls) {
    try {
      const mod = await import(/* @vite-ignore */ url);
      if (typeof mod?.createClient === 'function') {
        return mod.createClient;
      }
    } catch {
      // Try next CDN
    }
  }

  throw new Error('Unable to load Supabase JS SDK from CDN.');
}

export async function getSupabaseClient() {
  if (clientPromise) return clientPromise;
  clientPromise = (async () => {
    const createClient = await loadSupabaseCreateClient();
    return createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, {
      auth: {
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true
      },
      realtime: {
        params: {
          eventsPerSecond: 30
        }
      }
    });
  })();
  return clientPromise;
}

/**
 * Direct PostgREST RPC helper using fetch + publishable apikey (zero SDK startup delay).
 */
export async function callSupabaseRpc(fnName, args = {}, accessToken = null) {
  const headers = {
    apikey: SUPABASE_PUBLISHABLE_KEY,
    'Content-Type': 'application/json'
  };
  if (accessToken) {
    headers.Authorization = `Bearer ${accessToken}`;
  }

  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${encodeURIComponent(fnName)}`, {
    method: 'POST',
    headers,
    body: JSON.stringify(args)
  });

  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = null;
  }

  if (!res.ok) {
    const msg = data?.message || data?.error || `Supabase RPC ${fnName} failed (${res.status})`;
    throw new Error(msg);
  }
  return data;
}
