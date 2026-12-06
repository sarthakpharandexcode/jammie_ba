/**
 * Supabase-Backed Waitlist & Game Run Store
 * -----------------------------------------
 * Persists waitlist signups, referral attribution, and game runs in Supabase Postgres
 * via RPCs, with graceful fallback to local WaitlistStore if offline.
 */

export const DEFAULT_SUPABASE_URL = 'https://wbluqffycwfwenjmmjkf.supabase.co';
export const DEFAULT_SUPABASE_KEY = 'sb_publishable_lGBGvpSTZO45r5pH6kkcBw_khM7tdOI';

export class SupabaseWaitlistStore {
  constructor({
    supabaseUrl = process.env.SUPABASE_URL || DEFAULT_SUPABASE_URL,
    supabaseKey = process.env.SUPABASE_SECRET_KEY ||
      process.env.SUPABASE_SERVICE_ROLE_KEY ||
      process.env.SUPABASE_PUBLISHABLE_KEY ||
      DEFAULT_SUPABASE_KEY,
    fallbackStore = null
  } = {}) {
    this.supabaseUrl = String(supabaseUrl || '').replace(/\/+$/, '');
    this.supabaseKey = String(supabaseKey || '');
    this.fallbackStore = fallbackStore;
  }

  async callRpc(fnName, payload = {}) {
    const res = await fetch(`${this.supabaseUrl}/rest/v1/rpc/${encodeURIComponent(fnName)}`, {
      method: 'POST',
      headers: {
        apikey: this.supabaseKey,
        'Content-Type': 'application/json'
      },
      body: JSON.stringify(payload)
    });
    const text = await res.text();
    let data = null;
    try {
      data = text ? JSON.parse(text) : null;
    } catch {
      data = null;
    }
    if (!res.ok) {
      throw new Error(data?.message || data?.error || `Supabase RPC ${fnName} failed (${res.status})`);
    }
    return data;
  }

  async register({ name, email, referredBy, deviceId, completedChallenge, soloScore }) {
    try {
      const result = await this.callRpc('register_waitlist_signup', {
        p_name: String(name || ''),
        p_email: String(email || ''),
        p_referred_by: referredBy || null,
        p_device_id: deviceId || null,
        p_completed_challenge: Boolean(completedChallenge),
        p_solo_score: Number(soloScore || 0)
      });
      if (result && typeof result.ok === 'boolean') {
        return result;
      }
      throw new Error('Unexpected Supabase waitlist response');
    } catch (err) {
      if (this.fallbackStore) {
        return this.fallbackStore.register({ name, email, referredBy, deviceId, completedChallenge, soloScore });
      }
      return { ok: false, status: 502, error: err.message || 'Supabase waitlist request failed' };
    }
  }

  async getStats(code = null) {
    try {
      const stats = await this.callRpc('get_waitlist_stats', { p_code: code || null });
      if (stats && typeof stats.totalSignups === 'number') {
        return stats;
      }
      throw new Error('Unexpected Supabase stats response');
    } catch {
      if (this.fallbackStore) {
        return this.fallbackStore.getStats(code);
      }
      return { totalSignups: 0, code: code || null, verifiedCount: 0 };
    }
  }

  async logGameRun({ mode, playerId, playerName, brandName, roomCode, score, catches, mrr, rank }) {
    try {
      return await this.callRpc('log_game_run', {
        p_mode: mode || 'solo',
        p_player_id: playerId || 'anon',
        p_player_name: playerName || 'CREATOR',
        p_brand_name: brandName || null,
        p_room_code: roomCode || null,
        p_score: Number(score || 0),
        p_catches: Number(catches || 0),
        p_mrr: Number(mrr || 0),
        p_rank: rank != null ? Number(rank) : null
      });
    } catch {
      return { ok: false };
    }
  }
}
