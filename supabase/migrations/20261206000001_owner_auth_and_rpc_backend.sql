-- Marketing Mayhem × Jammie.AI — Owner Auth, RLS & RPC Backend

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.owner_setup (
  id integer primary key default 1 check (id = 1),
  passcode_hash text not null,
  updated_at timestamptz not null default now()
);

insert into private.owner_setup (id, passcode_hash)
values (
  1,
  encode(sha256(convert_to('JAMMIE-OWNER-2026', 'UTF8')), 'hex')
)
on conflict (id) do nothing;

create table if not exists public.app_owners (
  email text primary key check (position('@' in email) > 1),
  user_id uuid null references auth.users(id) on delete set null,
  added_by text null,
  created_at timestamptz not null default now()
);

alter table public.app_owners enable row level security;
revoke all on table public.app_owners from public, anon, authenticated;
grant select on table public.app_owners to authenticated;
grant select, insert, update, delete on table public.app_owners to service_role;

create or replace function private.is_verified_owner()
returns boolean
language sql
stable
security definer
set search_path = private, public, auth, pg_temp
as $$
  select exists (
    select 1
    from public.app_owners ao
    join auth.users u on lower(u.email) = lower(ao.email)
    where u.id = (select auth.uid())
      and u.email_confirmed_at is not null
  );
$$;

revoke all on function private.is_verified_owner() from public;

create policy "Owners can view authorized owner list"
  on public.app_owners
  for select
  to authenticated
  using ((select private.is_verified_owner()));

revoke all on table public.waitlist_signups from public, anon, authenticated;
grant select, delete on table public.waitlist_signups to authenticated;
grant select, insert, update, delete on table public.waitlist_signups to service_role;

drop policy if exists "Only verified owners can read waitlist" on public.waitlist_signups;
create policy "Only verified owners can read waitlist"
  on public.waitlist_signups
  for select
  to authenticated
  using ((select private.is_verified_owner()));

drop policy if exists "Only verified owners can delete waitlist" on public.waitlist_signups;
create policy "Only verified owners can delete waitlist"
  on public.waitlist_signups
  for delete
  to authenticated
  using ((select private.is_verified_owner()));

revoke all on table public.mp_rooms from public, anon, authenticated;
grant select on table public.mp_rooms to authenticated;
grant select, insert, update, delete on table public.mp_rooms to service_role;

drop policy if exists "Only verified owners can read mp_rooms" on public.mp_rooms;
create policy "Only verified owners can read mp_rooms"
  on public.mp_rooms
  for select
  to authenticated
  using ((select private.is_verified_owner()));

drop policy if exists "Only verified owners can delete game_runs" on public.game_runs;
grant delete on table public.game_runs to authenticated;
create policy "Only verified owners can delete game_runs"
  on public.game_runs
  for delete
  to authenticated
  using ((select private.is_verified_owner()));

create or replace function public.get_owner_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = private, public, auth, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_email text;
  v_confirmed timestamptz;
  v_is_owner boolean := false;
begin
  if v_uid is null then
    return jsonb_build_object('authenticated', false, 'emailVerified', false, 'isOwner', false, 'email', null);
  end if;

  select u.email, u.email_confirmed_at
  into v_email, v_confirmed
  from auth.users u
  where u.id = v_uid;

  if v_email is not null and v_confirmed is not null then
    v_is_owner := exists (
      select 1 from public.app_owners ao where lower(ao.email) = lower(v_email)
    );
  end if;

  return jsonb_build_object(
    'authenticated', true,
    'email', v_email,
    'emailVerified', v_confirmed is not null,
    'isOwner', v_is_owner
  );
end;
$$;

revoke all on function public.get_owner_status() from public;
grant execute on function public.get_owner_status() to authenticated;

create or replace function public.claim_owner_access(p_setup_key text)
returns jsonb
language plpgsql
security definer
set search_path = private, public, auth, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_email text;
  v_confirmed timestamptz;
  v_expected_hash text;
  v_given_hash text;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'error', 'Sign in with your email first.');
  end if;

  select u.email, u.email_confirmed_at
  into v_email, v_confirmed
  from auth.users u
  where u.id = v_uid;

  if v_email is null or v_confirmed is null then
    return jsonb_build_object('ok', false, 'error', 'Please verify your email address before claiming owner access.');
  end if;

  select passcode_hash into v_expected_hash from private.owner_setup where id = 1;
  v_given_hash := encode(sha256(convert_to(trim(coalesce(p_setup_key, '')), 'UTF8')), 'hex');

  if v_expected_hash is null or v_given_hash <> v_expected_hash then
    return jsonb_build_object('ok', false, 'error', 'Invalid Owner Access Key.');
  end if;

  insert into public.app_owners (email, user_id, added_by)
  values (lower(v_email), v_uid, 'self-claim')
  on conflict (email) do update
  set user_id = excluded.user_id;

  return jsonb_build_object('ok', true, 'email', lower(v_email), 'isOwner', true);
end;
$$;

revoke all on function public.claim_owner_access(text) from public;
grant execute on function public.claim_owner_access(text) to authenticated;

create or replace function public.manage_app_owner(p_action text, p_email text default null, p_new_key text default null)
returns jsonb
language plpgsql
security definer
set search_path = private, public, auth, pg_temp
as $$
declare
  v_caller_email text;
  v_target text := lower(trim(coalesce(p_email, '')));
  v_remaining integer;
begin
  if not private.is_verified_owner() then
    return jsonb_build_object('ok', false, 'error', 'Owner authorization required.');
  end if;

  select lower(u.email) into v_caller_email from auth.users u where u.id = auth.uid();

  if p_action = 'add' then
    if v_target !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then
      return jsonb_build_object('ok', false, 'error', 'Enter a valid owner email.');
    end if;
    insert into public.app_owners (email, added_by)
    values (v_target, v_caller_email)
    on conflict (email) do nothing;
    return jsonb_build_object('ok', true, 'email', v_target);
  elsif p_action = 'remove' then
    if v_target = v_caller_email then
      return jsonb_build_object('ok', false, 'error', 'You cannot remove your own active owner session.');
    end if;
    select count(*) into v_remaining from public.app_owners;
    if v_remaining <= 1 then
      return jsonb_build_object('ok', false, 'error', 'At least one owner must remain.');
    end if;
    delete from public.app_owners where email = v_target;
    return jsonb_build_object('ok', true, 'removed', v_target);
  elsif p_action = 'rotate_key' then
    if char_length(trim(coalesce(p_new_key, ''))) < 8 then
      return jsonb_build_object('ok', false, 'error', 'Owner Access Key must be at least 8 characters.');
    end if;
    update private.owner_setup
    set passcode_hash = encode(sha256(convert_to(trim(p_new_key), 'UTF8')), 'hex'),
        updated_at = now()
    where id = 1;
    return jsonb_build_object('ok', true);
  end if;

  return jsonb_build_object('ok', false, 'error', 'Unknown action.');
end;
$$;

revoke all on function public.manage_app_owner(text, text, text) from public;
grant execute on function public.manage_app_owner(text, text, text) to authenticated;

create or replace function public.generate_referral_code_sql(p_name text, p_email text, p_salt text default '')
returns text
language plpgsql
immutable
set search_path = public, pg_temp
as $$
declare
  v_prefix text;
  v_seed text;
  v_hash bigint := 0;
  v_i integer;
  v_ch integer;
begin
  v_prefix := left(regexp_replace(upper(coalesce(p_name, 'JAM')), '[^A-Z]', '', 'g'), 5);
  if v_prefix = '' then
    v_prefix := 'CREATOR';
  end if;
  v_seed := lower(coalesce(p_email, '')) || ':' || coalesce(p_salt, '');
  for v_i in 1..char_length(v_seed) loop
    v_ch := ascii(substr(v_seed, v_i, 1));
    v_hash := ((v_hash * 31 + v_ch) & 4294967295::bigint);
  end loop;
  return v_prefix || ((v_hash % 900) + 100)::text;
end;
$$;

create or replace function public.register_waitlist_signup(
  p_name text,
  p_email text,
  p_referred_by text default null,
  p_device_id text default null,
  p_completed_challenge boolean default false,
  p_solo_score integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = private, public, pg_temp
as $$
declare
  v_name text := left(trim(coalesce(p_name, '')), 40);
  v_email text := left(lower(trim(coalesce(p_email, ''))), 120);
  v_device text := nullif(left(trim(coalesce(p_device_id, '')), 32), '');
  v_incoming_ref text := nullif(left(regexp_replace(upper(coalesce(p_referred_by, '')), '[^A-Z0-9_-]', '', 'g'), 20), '');
  v_existing record;
  v_verified_count integer := 0;
  v_my_code text;
  v_attempt integer := 0;
  v_ref_owner record;
  v_attributed_to text := null;
  v_score integer := greatest(0, coalesce(p_solo_score, 0));
begin
  if char_length(v_name) < 2 then
    return jsonb_build_object('ok', false, 'status', 400, 'error', 'Please enter your name (at least 2 characters).');
  end if;
  if v_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then
    return jsonb_build_object('ok', false, 'status', 400, 'error', 'Please enter a valid email address.');
  end if;

  select name, email, referral_code, referred_by
  into v_existing
  from public.waitlist_signups
  where email = v_email
  limit 1;

  if found then
    select count(*)::integer into v_verified_count
    from public.waitlist_signups
    where referred_by = v_existing.referral_code;

    return jsonb_build_object(
      'ok', true,
      'status', 200,
      'record', jsonb_build_object(
        'name', v_existing.name,
        'email', v_existing.email,
        'referralCode', v_existing.referral_code,
        'referredBy', v_existing.referred_by,
        'verifiedCount', v_verified_count,
        'duplicateEmail', true
      )
    );
  end if;

  v_my_code := public.generate_referral_code_sql(v_name, v_email, floor(extract(epoch from clock_timestamp()) * 1000)::text);
  while exists (select 1 from public.waitlist_signups where referral_code = v_my_code) and v_attempt < 15 loop
    v_attempt := v_attempt + 1;
    v_my_code := public.generate_referral_code_sql(v_name, v_email, floor(extract(epoch from clock_timestamp()) * 1000)::text || '-' || v_attempt::text);
  end loop;

  if v_incoming_ref is not null and v_incoming_ref <> v_my_code and coalesce(p_completed_challenge, false) then
    select email, device_id into v_ref_owner
    from public.waitlist_signups
    where referral_code = v_incoming_ref
    limit 1;

    if not found or ((v_device is null or v_ref_owner.device_id is distinct from v_device) and v_ref_owner.email is distinct from v_email) then
      v_attributed_to := v_incoming_ref;
    end if;
  end if;

  insert into public.waitlist_signups (
    name, email, referral_code, referred_by, device_id, completed_challenge, solo_score
  ) values (
    v_name, v_email, v_my_code, v_attributed_to, v_device, coalesce(p_completed_challenge, false), v_score
  )
  on conflict (email) do nothing;

  select name, email, referral_code, referred_by
  into v_existing
  from public.waitlist_signups
  where email = v_email
  limit 1;

  if v_existing.referral_code <> v_my_code then
    select count(*)::integer into v_verified_count
    from public.waitlist_signups
    where referred_by = v_existing.referral_code;

    return jsonb_build_object(
      'ok', true,
      'status', 200,
      'record', jsonb_build_object(
        'name', v_existing.name,
        'email', v_existing.email,
        'referralCode', v_existing.referral_code,
        'referredBy', v_existing.referred_by,
        'verifiedCount', v_verified_count,
        'duplicateEmail', true
      )
    );
  end if;

  return jsonb_build_object(
    'ok', true,
    'status', 201,
    'record', jsonb_build_object(
      'name', v_existing.name,
      'email', v_existing.email,
      'referralCode', v_existing.referral_code,
      'referredBy', v_existing.referred_by,
      'verifiedCount', 0,
      'duplicateEmail', false
    )
  );
end;
$$;

revoke all on function public.register_waitlist_signup(text, text, text, text, boolean, integer) from public;
grant execute on function public.register_waitlist_signup(text, text, text, text, boolean, integer) to anon, authenticated;

create or replace function public.get_waitlist_stats(p_code text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = private, public, pg_temp
as $$
declare
  v_total integer := 0;
  v_code text := nullif(left(regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9_-]', '', 'g'), 20), '');
  v_verified integer := 0;
begin
  select count(*)::integer into v_total from public.waitlist_signups;
  if v_code is not null then
    select count(*)::integer into v_verified from public.waitlist_signups where referred_by = v_code;
  end if;
  return jsonb_build_object('totalSignups', v_total, 'code', v_code, 'verifiedCount', v_verified);
end;
$$;

revoke all on function public.get_waitlist_stats(text) from public;
grant execute on function public.get_waitlist_stats(text) to anon, authenticated;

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
security definer
set search_path = private, public, pg_temp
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

revoke all on function public.log_game_run(text, text, text, text, text, integer, integer, integer, integer) from public;
grant execute on function public.log_game_run(text, text, text, text, text, integer, integer, integer, integer) to anon, authenticated;

create or replace function public.get_owner_dashboard_data()
returns jsonb
language plpgsql
stable
security definer
set search_path = private, public, auth, pg_temp
as $$
declare
  v_signups jsonb;
  v_runs jsonb;
  v_rooms jsonb;
  v_owners jsonb;
  v_total_signups integer;
  v_verified_referrals integer;
begin
  if not private.is_verified_owner() then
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

revoke all on function public.get_owner_dashboard_data() from public;
grant execute on function public.get_owner_dashboard_data() to authenticated;
