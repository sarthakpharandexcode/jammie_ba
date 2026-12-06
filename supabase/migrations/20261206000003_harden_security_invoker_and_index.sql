-- Add covering index for app_owners.user_id foreign key & switch non-PII RPCs to SECURITY INVOKER
create index if not exists idx_app_owners_user_id
  on public.app_owners (user_id)
  where user_id is not null;

grant insert on table public.game_runs to anon, authenticated;
drop policy if exists "Players can record valid game runs" on public.game_runs;
create policy "Players can record valid game runs"
  on public.game_runs
  for insert
  to anon, authenticated
  with check (
    char_length(trim(player_name)) > 0
    and score >= 0
    and catches >= 0
    and mrr >= 0
  );

create or replace function public.log_game_run(
  p_mode text,
  p_player_id text,
  p_player_name text,
  p_brand_name text default null,
  p_room_code text default null,
  p_score integer default 0,
  p_catches integer default 0,
  p_mrr integer default 0,
  p_rank integer default null
)
returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_mode text := case when p_mode = 'multiplayer' then 'multiplayer' else 'solo' end;
  v_room text := nullif(left(regexp_replace(upper(coalesce(p_room_code, '')), '[^A-Z0-9]', '', 'g'), 6), '');
  v_row_id bigint;
begin
  insert into public.game_runs (
    mode, room_code, player_id, player_name, brand_name, score, catches, mrr, rank
  ) values (
    v_mode,
    v_room,
    coalesce(nullif(left(trim(coalesce(p_player_id, '')), 40), ''), 'anon'),
    coalesce(nullif(left(trim(coalesce(p_player_name, '')), 40), ''), 'CREATOR'),
    nullif(left(trim(coalesce(p_brand_name, '')), 40), ''),
    greatest(0, coalesce(p_score, 0)),
    greatest(0, coalesce(p_catches, 0)),
    greatest(0, coalesce(p_mrr, 0)),
    case when p_rank is not null and p_rank >= 1 then p_rank else null end
  )
  returning id into v_row_id;

  return jsonb_build_object('ok', true, 'id', v_row_id);
end;
$$;

create or replace function public.get_owner_dashboard_data()
returns jsonb
language plpgsql
stable
security invoker
set search_path = public, pg_temp
as $$
declare
  v_signups jsonb;
  v_runs jsonb;
  v_rooms jsonb;
  v_owners jsonb;
  v_total_signups integer;
  v_verified_referrals integer;
begin
  if not exists (select 1 from public.app_owners) then
    return jsonb_build_object('ok', false, 'error', 'Forbidden: Owner email authentication required.');
  end if;

  select count(*)::integer into v_total_signups from public.waitlist_signups;
  select count(*)::integer into v_verified_referrals from public.waitlist_signups where referred_by is not null;

  select coalesce(jsonb_agg(row_to_json(s)::jsonb order by s.created_at desc), '[]'::jsonb)
  into v_signups
  from (
    select
      w.id,
      w.name,
      w.email,
      w.referral_code,
      w.referred_by,
      w.device_id,
      w.completed_challenge,
      w.solo_score,
      w.created_at,
      (select count(*)::integer from public.waitlist_signups r where r.referred_by = w.referral_code) as verified_count
    from public.waitlist_signups w
    order by w.created_at desc
    limit 500
  ) s;

  select coalesce(jsonb_agg(row_to_json(gr)::jsonb order by gr.created_at desc), '[]'::jsonb)
  into v_runs
  from (
    select id, mode, room_code, player_id, player_name, brand_name, score, catches, mrr, rank, created_at
    from public.game_runs
    order by created_at desc
    limit 200
  ) gr;

  select coalesce(jsonb_agg(row_to_json(rm)::jsonb order by rm.updated_at desc), '[]'::jsonb)
  into v_rooms
  from (
    select code, status, host_id, players, created_at, updated_at
    from public.mp_rooms
    order by updated_at desc
    limit 50
  ) rm;

  select coalesce(jsonb_agg(row_to_json(ow)::jsonb order by ow.created_at asc), '[]'::jsonb)
  into v_owners
  from (
    select email, added_by, created_at
    from public.app_owners
    order by created_at asc
  ) ow;

  return jsonb_build_object(
    'ok', true,
    'summary', jsonb_build_object(
      'totalSignups', v_total_signups,
      'verifiedReferrals', v_verified_referrals,
      'totalRuns', jsonb_array_length(v_runs),
      'activeRooms', jsonb_array_length(v_rooms)
    ),
    'signups', v_signups,
    'runs', v_runs,
    'rooms', v_rooms,
    'owners', v_owners
  );
end;
$$;
