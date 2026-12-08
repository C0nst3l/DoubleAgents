create table if not exists public.lobbies (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[0-9]{6}$'),
  leader_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'waiting' check (status in ('waiting', 'started', 'closed')),
  created_at timestamptz not null default now(),
  started_at timestamptz
);

create table if not exists public.lobby_players (
  lobby_id uuid not null references public.lobbies(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 24),
  joined_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  primary key (lobby_id, user_id)
);

create index if not exists lobby_players_order_idx
  on public.lobby_players (lobby_id, joined_at);

create table if not exists public.lobby_join_attempts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  window_started_at timestamptz not null default now(),
  attempt_count integer not null default 0
);

alter table public.lobbies enable row level security;
alter table public.lobby_players enable row level security;
alter table public.lobby_join_attempts enable row level security;

create or replace function public.is_lobby_member(p_lobby_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.lobby_players p
    where p.lobby_id = p_lobby_id
      and p.user_id = (select auth.uid())
  );
$$;

revoke all on function public.is_lobby_member(uuid) from public, anon, authenticated;
grant execute on function public.is_lobby_member(uuid) to authenticated;

drop policy if exists "Lobby members can read their lobby" on public.lobbies;
create policy "Lobby members can read their lobby"
  on public.lobbies for select to authenticated
  using (public.is_lobby_member(id));

drop policy if exists "Lobby members can read their roster" on public.lobby_players;
create policy "Lobby members can read their roster"
  on public.lobby_players for select to authenticated
  using (public.is_lobby_member(lobby_id));

revoke all on public.lobbies, public.lobby_players, public.lobby_join_attempts from anon, authenticated;
grant select on public.lobbies, public.lobby_players to authenticated;

create or replace function public.prune_lobby(p_lobby_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_leader_id uuid;
  v_status text;
  v_successor_id uuid;
  v_leader_seen timestamptz;
begin
  select l.leader_id, l.status
    into v_leader_id, v_status
    from public.lobbies l
    where l.id = p_lobby_id
    for update;

  if not found or v_status <> 'waiting' then
    return;
  end if;

  delete from public.lobby_players p
    where p.lobby_id = p_lobby_id
      and p.user_id <> v_leader_id
      and p.last_seen_at < now() - interval '2 minutes';

  select p.last_seen_at into v_leader_seen
    from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_leader_id;

  if v_leader_seen is null then
    update public.lobbies l set status = 'closed'
      where l.id = p_lobby_id and l.status = 'waiting';
    return;
  end if;

  if v_leader_seen < now() - interval '60 seconds' then
    select p.user_id into v_successor_id
      from public.lobby_players p
      where p.lobby_id = p_lobby_id
        and p.user_id <> v_leader_id
        and p.last_seen_at >= now() - interval '60 seconds'
      order by p.joined_at, p.user_id
      limit 1;

    if v_successor_id is not null then
      update public.lobbies l set leader_id = v_successor_id
        where l.id = p_lobby_id and l.status = 'waiting';
    elsif v_leader_seen < now() - interval '2 minutes' then
      update public.lobbies l set status = 'closed'
        where l.id = p_lobby_id and l.status = 'waiting';
    end if;
  end if;
end;
$$;

revoke all on function public.prune_lobby(uuid) from public, anon, authenticated;

create or replace function public.create_lobby(p_display_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_lobby_id uuid;
  v_code text;
  v_attempt integer;
  v_name text := btrim(p_display_name);
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if v_name is null or char_length(v_name) not between 1 and 24 then
    raise exception 'Display names must be between 1 and 24 characters.';
  end if;

  delete from public.lobbies l
    where (
      l.status = 'waiting'
      and l.created_at < now() - interval '2 minutes'
      and not exists (
        select 1 from public.lobby_players p
        where p.lobby_id = l.id
          and p.last_seen_at >= now() - interval '2 minutes'
      )
    ) or (
      l.status in ('started', 'closed')
      and l.created_at < now() - interval '1 day'
    );

  for v_attempt in 1..10 loop
    v_lobby_id := null;
    v_code := lpad(floor(random() * 1000000)::integer::text, 6, '0');
    insert into public.lobbies (code, leader_id)
      values (v_code, v_user_id)
      on conflict (code) do nothing
      returning id into v_lobby_id;

    if v_lobby_id is not null then
      exit;
    end if;
  end loop;

  if v_lobby_id is null then
    raise exception 'Could not create a unique lobby code. Please try again.';
  end if;

  insert into public.lobby_players (lobby_id, user_id, display_name)
    values (v_lobby_id, v_user_id, v_name);

  return jsonb_build_object('lobby_id', v_lobby_id, 'lobby_code', v_code);
end;
$$;

create or replace function public.join_lobby(p_code text, p_display_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_lobby_id uuid;
  v_status text;
  v_name text := btrim(p_display_name);
  v_attempt_count integer;
  v_is_member boolean;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if v_name is null or char_length(v_name) not between 1 and 24 then
    raise exception 'Display names must be between 1 and 24 characters.';
  end if;

  insert into public.lobby_join_attempts as existing_attempts (user_id, window_started_at, attempt_count)
    values (v_user_id, now(), 1)
    on conflict (user_id) do update
      set window_started_at = case
            when existing_attempts.window_started_at < now() - interval '1 minute' then now()
            else existing_attempts.window_started_at
          end,
          attempt_count = case
            when existing_attempts.window_started_at < now() - interval '1 minute' then 1
            else existing_attempts.attempt_count + 1
          end
    returning attempt_count into v_attempt_count;

  if v_attempt_count > 10 then
    return jsonb_build_object('error', 'Too many code attempts. Wait a minute before trying again.');
  end if;

  if p_code is null or p_code !~ '^[0-9]{6}$' then
    return jsonb_build_object('error', 'Enter a valid six-digit lobby code.');
  end if;

  select l.id, l.status
    into v_lobby_id, v_status
    from public.lobbies l
    where l.code = p_code
    for update;

  if not found or v_status <> 'waiting' then
    return jsonb_build_object('error', 'That lobby code is invalid or the lobby is no longer waiting.');
  end if;

  perform public.prune_lobby(v_lobby_id);
  select l.status into v_status
    from public.lobbies l where l.id = v_lobby_id;
  if v_status <> 'waiting' then
    return jsonb_build_object('error', 'That lobby is no longer accepting players.');
  end if;

  select exists (
    select 1 from public.lobby_players p
    where p.lobby_id = v_lobby_id and p.user_id = v_user_id
  ) into v_is_member;

  if v_is_member then
    update public.lobby_players p
      set display_name = v_name, last_seen_at = now()
      where p.lobby_id = v_lobby_id and p.user_id = v_user_id;
  else
    if (select count(*) from public.lobby_players p where p.lobby_id = v_lobby_id) >= 15 then
      return jsonb_build_object('error', 'This lobby is full (15 players).');
    end if;
    insert into public.lobby_players (lobby_id, user_id, display_name)
      values (v_lobby_id, v_user_id, v_name);
  end if;

  delete from public.lobby_join_attempts a where a.user_id = v_user_id;
  return jsonb_build_object('lobby_id', v_lobby_id, 'lobby_code', p_code);
end;
$$;

create or replace function public.get_lobby_state(p_lobby_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_status text;
  v_code text;
  v_leader_id uuid;
  v_players jsonb;
  v_player_count integer;
  v_active_count integer;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not exists (
    select 1 from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id
  ) then
    raise exception 'You are not a member of this lobby.';
  end if;

  perform public.prune_lobby(p_lobby_id);

  select l.status, l.code, l.leader_id
    into v_status, v_code, v_leader_id
    from public.lobbies l where l.id = p_lobby_id;
  if not found then raise exception 'This lobby no longer exists.'; end if;

  if not exists (
    select 1 from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id
  ) then
    return jsonb_build_object('status', v_status, 'removed', true);
  end if;

  if v_status = 'started' then
    return jsonb_build_object('status', 'started', 'code', v_code);
  end if;
  if v_status = 'closed' then
    return jsonb_build_object('status', 'closed', 'code', v_code);
  end if;

  select count(*)::integer,
         count(*) filter (where p.last_seen_at >= now() - interval '60 seconds')::integer,
         coalesce(jsonb_agg(
           jsonb_build_object(
             'user_id', p.user_id,
             'display_name', p.display_name,
             'is_leader', p.user_id = v_leader_id,
             'online', p.last_seen_at >= now() - interval '60 seconds'
           )
           order by (p.user_id = v_leader_id) desc, p.joined_at, p.user_id
         ), '[]'::jsonb)
    into v_player_count, v_active_count, v_players
    from public.lobby_players p
    where p.lobby_id = p_lobby_id;

  return jsonb_build_object(
    'id', p_lobby_id,
    'code', v_code,
    'status', v_status,
    'leader_id', v_leader_id,
    'players', v_players,
    'player_count', v_player_count,
    'active_count', v_active_count
  );
end;
$$;

create or replace function public.heartbeat_lobby(p_lobby_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_status text;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not exists (
    select 1 from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id
  ) then
    raise exception 'You are not a member of this lobby.';
  end if;

  perform public.prune_lobby(p_lobby_id);

  select l.status into v_status from public.lobbies l where l.id = p_lobby_id;
  if not found then return jsonb_build_object('status', 'closed'); end if;
  if v_status <> 'waiting' then return jsonb_build_object('status', v_status); end if;

  update public.lobby_players p
    set last_seen_at = now()
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id;
  if not found then return jsonb_build_object('status', 'removed'); end if;

  return jsonb_build_object('status', 'waiting');
end;
$$;

create or replace function public.start_lobby(p_lobby_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_leader_id uuid;
  v_status text;
  v_active_count integer;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  select l.leader_id, l.status into v_leader_id, v_status
    from public.lobbies l where l.id = p_lobby_id for update;
  if not found then raise exception 'This lobby no longer exists.'; end if;
  if v_leader_id <> v_user_id then
    return jsonb_build_object('error', 'Only the Party Leader can start the mission.');
  end if;
  if not exists (
    select 1 from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id
  ) then
    return jsonb_build_object('error', 'You are not a member of this lobby.');
  end if;

  perform public.prune_lobby(p_lobby_id);
  select l.leader_id, l.status into v_leader_id, v_status
    from public.lobbies l where l.id = p_lobby_id;
  if v_status <> 'waiting' then
    return jsonb_build_object('error', 'This lobby is no longer waiting.');
  end if;
  if v_leader_id <> v_user_id then
    return jsonb_build_object('error', 'Only the Party Leader can start the mission.');
  end if;

  select count(*)::integer into v_active_count
    from public.lobby_players p
    where p.lobby_id = p_lobby_id
      and p.last_seen_at >= now() - interval '60 seconds';

  if v_active_count < 7 then
    return jsonb_build_object('error', 'At least 7 players must be online to start.');
  end if;

  update public.lobbies l set status = 'started', started_at = now()
    where l.id = p_lobby_id and l.status = 'waiting';
  return jsonb_build_object('status', 'started');
end;
$$;

create or replace function public.leave_lobby(p_lobby_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_leader_id uuid;
  v_successor_id uuid;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  select l.leader_id into v_leader_id from public.lobbies l
    where l.id = p_lobby_id for update;
  if not found then return jsonb_build_object('status', 'left'); end if;

  if v_leader_id = v_user_id then
    select p.user_id into v_successor_id
      from public.lobby_players p
      where p.lobby_id = p_lobby_id
        and p.user_id <> v_user_id
      order by (p.last_seen_at >= now() - interval '60 seconds') desc, p.joined_at, p.user_id
      limit 1;

    if v_successor_id is null then
      update public.lobbies l set status = 'closed'
        where l.id = p_lobby_id and l.status = 'waiting';
    else
      update public.lobbies l set leader_id = v_successor_id
        where l.id = p_lobby_id and l.status = 'waiting';
    end if;
  end if;

  delete from public.lobby_players p
    where p.lobby_id = p_lobby_id and p.user_id = v_user_id;
  return jsonb_build_object('status', 'left');
end;
$$;

revoke all on function public.create_lobby(text) from public, anon;
revoke all on function public.join_lobby(text, text) from public, anon;
revoke all on function public.get_lobby_state(uuid) from public, anon;
revoke all on function public.heartbeat_lobby(uuid) from public, anon;
revoke all on function public.start_lobby(uuid) from public, anon;
revoke all on function public.leave_lobby(uuid) from public, anon;

grant execute on function public.create_lobby(text) to authenticated;
grant execute on function public.join_lobby(text, text) to authenticated;
grant execute on function public.get_lobby_state(uuid) to authenticated;
grant execute on function public.heartbeat_lobby(uuid) to authenticated;
grant execute on function public.start_lobby(uuid) to authenticated;
grant execute on function public.leave_lobby(uuid) to authenticated;

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'lobbies'
  ) then
    alter publication supabase_realtime add table public.lobbies;
  end if;

  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'lobby_players'
  ) then
    alter publication supabase_realtime add table public.lobby_players;
  end if;
end;
$$;
