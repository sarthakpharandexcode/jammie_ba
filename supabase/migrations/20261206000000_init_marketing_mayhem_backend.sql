-- Marketing Mayhem × Jammie.AI — Supabase Postgres Schema
-- Applied to project wbluqffycwfwenjmmjkf

-- 1. Waitlist & Referral Integrity table
create table if not exists public.waitlist_signups (
  id bigint generated always as identity primary key,
  name text not null check (char_length(trim(name)) between 2 and 40),
  email text not null unique,
  referral_code text not null unique,
  referred_by text null,
  device_id text null,
  completed_challenge boolean not null default false,
  solo_score integer not null default 0 check (solo_score >= 0),
  created_at timestamptz not null default now()
);

create index if not exists idx_waitlist_signups_referred_by
  on public.waitlist_signups (referred_by)
  where referred_by is not null;

create index if not exists idx_waitlist_signups_device_id
  on public.waitlist_signups (device_id)
  where device_id is not null;

create index if not exists idx_waitlist_signups_created_at
  on public.waitlist_signups (created_at desc);

alter table public.waitlist_signups enable row level security;

revoke all on table public.waitlist_signups from public, anon, authenticated;
grant select, insert, update, delete on table public.waitlist_signups to service_role;
grant usage, select on sequence public.waitlist_signups_id_seq to service_role;

-- 2. Multiplayer Room Registry
create table if not exists public.mp_rooms (
  code text primary key check (code ~ '^[A-Z0-9]{3,6}$'),
  status text not null default 'LOBBY' check (status in ('LOBBY', 'ACTIVE', 'FINISHED')),
  host_id text not null,
  players jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_mp_rooms_status_updated
  on public.mp_rooms (status, updated_at desc);

alter table public.mp_rooms enable row level security;

revoke all on table public.mp_rooms from public, anon, authenticated;
grant select, insert, update, delete on table public.mp_rooms to service_role;

-- 3. Game Runs / Leaderboard History
create table if not exists public.game_runs (
  id bigint generated always as identity primary key,
  mode text not null check (mode in ('solo', 'multiplayer')),
  room_code text null,
  player_id text not null,
  player_name text not null,
  brand_name text null,
  score integer not null default 0 check (score >= 0),
  catches integer not null default 0 check (catches >= 0),
  mrr integer not null default 0 check (mrr >= 0),
  rank integer null check (rank is null or rank >= 1),
  created_at timestamptz not null default now()
);

create index if not exists idx_game_runs_mode_score
  on public.game_runs (mode, score desc, created_at desc);

alter table public.game_runs enable row level security;

revoke all on table public.game_runs from public, anon, authenticated;
grant select on table public.game_runs to anon, authenticated;
grant select, insert, update, delete on table public.game_runs to service_role;
grant usage, select on sequence public.game_runs_id_seq to service_role;

create policy "Public leaderboard runs are readable"
  on public.game_runs
  for select
  to anon, authenticated
  using (true);
