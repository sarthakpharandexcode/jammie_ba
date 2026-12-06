-- Multiplayer room lifecycle RPCs (cross-device room registry via Supabase)
create or replace function public.sanitize_room_code_sql(p_raw text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select left(regexp_replace(upper(coalesce(p_raw, '')), '[^A-Z0-9]', '', 'g'), 6);
$$;

create or replace function public.create_mp_room(
  p_player_id text,
  p_player_name text default 'CREATOR',
  p_requested_code text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code text := public.sanitize_room_code_sql(p_requested_code);
  v_chars text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_attempt integer := 0;
  v_i integer;
  v_player jsonb;
  v_players jsonb;
begin
  if coalesce(trim(p_player_id), '') = '' then
    return jsonb_build_object('ok', false, 'error', 'Missing player id');
  end if;

  delete from public.mp_rooms where updated_at < now() - interval '2 hours';

  if char_length(v_code) < 3 or exists (select 1 from public.mp_rooms where code = v_code) then
    loop
      v_code := '';
      for v_i in 1..4 loop
        v_code := v_code || substr(v_chars, 1 + floor(random() * length(v_chars))::integer, 1);
      end loop;
      exit when not exists (select 1 from public.mp_rooms where code = v_code) or v_attempt >= 20;
      v_attempt := v_attempt + 1;
    end loop;
  end if;

  v_player := jsonb_build_object(
    'id', left(trim(p_player_id), 40),
    'name', coalesce(nullif(left(upper(trim(coalesce(p_player_name, 'CREATOR'))), 24), ''), 'CREATOR'),
    'score', 0,
    'catches', 0,
    'boostRemaining', 0,
    'isHost', true,
    'joinedAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint
  );
  v_players := jsonb_build_array(v_player);

  insert into public.mp_rooms (code, status, host_id, players, updated_at)
  values (v_code, 'LOBBY', v_player->>'id', v_players, now());

  return jsonb_build_object(
    'ok', true,
    'room', jsonb_build_object(
      'code', v_code,
      'status', 'LOBBY',
      'hostId', v_player->>'id',
      'players', v_players
    )
  );
end;
$$;

revoke all on function public.create_mp_room(text, text, text) from public;
grant execute on function public.create_mp_room(text, text, text) to anon, authenticated;

create or replace function public.join_mp_room(
  p_code text,
  p_player_id text,
  p_player_name text default 'RIVAL'
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code text := public.sanitize_room_code_sql(p_code);
  v_pid text := left(trim(coalesce(p_player_id, '')), 40);
  v_pname text := coalesce(nullif(left(upper(trim(coalesce(p_player_name, 'RIVAL'))), 24), ''), 'RIVAL');
  v_room record;
  v_players jsonb;
  v_new_players jsonb := '[]'::jsonb;
  v_elem jsonb;
  v_found boolean := false;
begin
  if v_pid = '' then
    return jsonb_build_object('ok', false, 'error', 'Missing player id');
  end if;

  select code, status, host_id, players
  into v_room
  from public.mp_rooms
  where code = v_code
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', format('Playground "%s" not found.', coalesce(nullif(v_code, ''), '?')));
  end if;
  if v_room.status = 'FINISHED' then
    return jsonb_build_object('ok', false, 'error', format('Playground "%s" has already finished.', v_code));
  end if;

  v_players := coalesce(v_room.players, '[]'::jsonb);
  for v_elem in select * from jsonb_array_elements(v_players) loop
    if v_elem->>'id' = v_pid then
      v_found := true;
      v_elem := jsonb_set(v_elem, '{name}', to_jsonb(v_pname));
    end if;
    v_new_players := v_new_players || jsonb_build_array(v_elem);
  end loop;

  if v_room.status = 'ACTIVE' and not v_found then
    return jsonb_build_object('ok', false, 'error', format('Match in "%s" already started.', v_code));
  end if;
  if jsonb_array_length(v_players) >= 4 and not v_found then
    return jsonb_build_object('ok', false, 'error', format('Playground "%s" is full (4/4 humans).', v_code));
  end if;

  if not v_found then
    v_new_players := v_new_players || jsonb_build_array(jsonb_build_object(
      'id', v_pid,
      'name', v_pname,
      'score', 0,
      'catches', 0,
      'boostRemaining', 0,
      'isHost', false,
      'joinedAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint
    ));
  end if;

  update public.mp_rooms
  set players = v_new_players, updated_at = now()
  where code = v_code;

  return jsonb_build_object(
    'ok', true,
    'room', jsonb_build_object(
      'code', v_code,
      'status', v_room.status,
      'hostId', v_room.host_id,
      'players', v_new_players
    )
  );
end;
$$;

revoke all on function public.join_mp_room(text, text, text) from public;
grant execute on function public.join_mp_room(text, text, text) to anon, authenticated;

create or replace function public.leave_mp_room(
  p_code text,
  p_player_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code text := public.sanitize_room_code_sql(p_code);
  v_pid text := left(trim(coalesce(p_player_id, '')), 40);
  v_room record;
  v_remaining jsonb := '[]'::jsonb;
  v_elem jsonb;
  v_host_id text;
  v_host_changed boolean := false;
  v_next_host text;
  v_final_players jsonb := '[]'::jsonb;
begin
  select code, status, host_id, players
  into v_room
  from public.mp_rooms
  where code = v_code
  for update;

  if not found then
    return jsonb_build_object('ok', true, 'room', null, 'hostChanged', false);
  end if;

  for v_elem in select * from jsonb_array_elements(coalesce(v_room.players, '[]'::jsonb)) loop
    if v_elem->>'id' <> v_pid then
      v_remaining := v_remaining || jsonb_build_array(v_elem);
    end if;
  end loop;

  if jsonb_array_length(v_remaining) = 0 then
    delete from public.mp_rooms where code = v_code;
    return jsonb_build_object('ok', true, 'room', null, 'hostChanged', false);
  end if;

  v_host_id := v_room.host_id;
  if v_host_id = v_pid then
    select elem->>'id'
    into v_next_host
    from jsonb_array_elements(v_remaining) as elem
    order by coalesce((elem->>'joinedAt')::bigint, 0) asc
    limit 1;
    v_host_id := coalesce(v_next_host, v_remaining->0->>'id');
    v_host_changed := true;
  end if;

  for v_elem in select * from jsonb_array_elements(v_remaining) loop
    v_elem := jsonb_set(v_elem, '{isHost}', to_jsonb((v_elem->>'id') = v_host_id));
    v_final_players := v_final_players || jsonb_build_array(v_elem);
  end loop;

  update public.mp_rooms
  set host_id = v_host_id, players = v_final_players, updated_at = now()
  where code = v_code;

  return jsonb_build_object(
    'ok', true,
    'hostChanged', v_host_changed,
    'newHostId', v_host_id,
    'room', jsonb_build_object(
      'code', v_code,
      'status', v_room.status,
      'hostId', v_host_id,
      'players', v_final_players
    )
  );
end;
$$;

revoke all on function public.leave_mp_room(text, text) from public;
grant execute on function public.leave_mp_room(text, text) to anon, authenticated;

create or replace function public.update_mp_room_status(
  p_code text,
  p_requester_id text,
  p_status text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code text := public.sanitize_room_code_sql(p_code);
  v_room record;
begin
  if p_status not in ('LOBBY', 'ACTIVE', 'FINISHED') then
    return jsonb_build_object('ok', false, 'error', 'Invalid status');
  end if;

  select code, status, host_id, players
  into v_room
  from public.mp_rooms
  where code = v_code
  for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'Room not found');
  end if;
  if v_room.host_id <> p_requester_id then
    return jsonb_build_object('ok', false, 'error', 'Only host can change room status');
  end if;

  update public.mp_rooms
  set status = p_status, updated_at = now()
  where code = v_code;

  return jsonb_build_object(
    'ok', true,
    'room', jsonb_build_object(
      'code', v_code,
      'status', p_status,
      'hostId', v_room.host_id,
      'players', v_room.players
    )
  );
end;
$$;

revoke all on function public.update_mp_room_status(text, text, text) from public;
grant execute on function public.update_mp_room_status(text, text, text) to anon, authenticated;
