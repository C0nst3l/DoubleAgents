create table if not exists public.games (
  id uuid primary key default gen_random_uuid(),
  lobby_id uuid not null unique references public.lobbies(id) on delete cascade,
  phase text not null check (phase in (
    'role_reveal', 'story_intro', 'story_advance', 'night', 'dawn',
    'discussion', 'vote', 'runoff', 'vote_result', 'game_over'
  )),
  round_no integer not null default 1 check (round_no > 0),
  story_key text,
  vote_stage integer not null default 1 check (vote_stage in (1, 2)),
  runoff_targets uuid[] not null default '{}',
  phase_started_at timestamptz not null default clock_timestamp(),
  phase_deadline timestamptz,
  min_phase_deadline timestamptz,
  is_demo boolean not null default false,
  demo_owner_id uuid,
  winner text check (winner in ('civilians', 'double_agents')),
  last_result jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp()
);

create table if not exists public.game_players (
  game_id uuid not null references public.games(id) on delete cascade,
  user_id uuid not null,
  display_name text not null check (char_length(display_name) between 1 and 24),
  role text not null check (role in ('civilian', 'double_agent')),
  is_bot boolean not null default false,
  is_alive boolean not null default true,
  role_ready boolean not null default false,
  discussion_ready boolean not null default false,
  last_seen_at timestamptz not null default clock_timestamp(),
  primary key (game_id, user_id)
);

alter table public.games
  add column if not exists is_demo boolean not null default false;
alter table public.games
  add column if not exists demo_owner_id uuid;
alter table public.game_players
  add column if not exists is_bot boolean not null default false;

-- Demo soldiers use synthetic player IDs instead of auth.users IDs.
do $$
declare
  v_constraint_name text;
begin
  for v_constraint_name in
    select c.conname
    from pg_constraint c
    where c.conrelid = 'public.game_players'::regclass
      and c.contype = 'f'
      and c.confrelid = 'auth.users'::regclass
  loop
    execute format('alter table public.game_players drop constraint %I', v_constraint_name);
  end loop;
end;
$$;

create table if not exists public.game_votes (
  game_id uuid not null,
  round_no integer not null,
  vote_type text not null check (vote_type in ('night', 'day')),
  vote_stage integer not null check (vote_stage in (1, 2)),
  voter_id uuid not null,
  target_id uuid not null,
  submitted_at timestamptz not null default clock_timestamp(),
  primary key (game_id, round_no, vote_type, vote_stage, voter_id),
  foreign key (game_id, voter_id) references public.game_players(game_id, user_id) on delete cascade,
  foreign key (game_id, target_id) references public.game_players(game_id, user_id) on delete cascade
);

create table if not exists public.game_events (
  id bigint generated always as identity primary key,
  game_id uuid not null references public.games(id) on delete cascade,
  round_no integer not null,
  phase text not null,
  event_type text not null,
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default clock_timestamp()
);

create table if not exists public.game_story_timing (
  story_key text primary key,
  character_count integer not null check (character_count > 0)
);

insert into public.game_story_timing (story_key, character_count)
values
  ('intro_1', 158),
  ('intro_2', 168),
  ('advance_1', 193),
  ('advance_2', 232),
  ('advance_3', 231),
  ('advance_4', 251),
  ('advance_5', 221),
  ('advance_6', 231)
on conflict (story_key) do update
  set character_count = excluded.character_count;

create index if not exists game_players_alive_idx
  on public.game_players (game_id, is_alive, role);

create index if not exists game_events_game_idx
  on public.game_events (game_id, id desc);

alter table public.games enable row level security;
alter table public.game_players enable row level security;
alter table public.game_votes enable row level security;
alter table public.game_events enable row level security;
alter table public.game_story_timing enable row level security;

revoke all on public.games, public.game_players, public.game_votes,
  public.game_events, public.game_story_timing
  from public, anon, authenticated;
revoke all on sequence public.game_events_id_seq from public, anon, authenticated;

create or replace function public.is_game_member(p_game_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.game_players p
    where p.game_id = p_game_id
      and p.user_id = (select auth.uid())
  );
$$;

revoke all on function public.is_game_member(uuid) from public, anon, authenticated;
grant execute on function public.is_game_member(uuid) to authenticated;

drop policy if exists "Game members can receive game refreshes" on realtime.messages;
create policy "Game members can receive game refreshes"
  on realtime.messages for select to authenticated
  using (
    extension = 'broadcast'
    and split_part(realtime.topic(), ':', 1) = 'game'
    and case
      when split_part(realtime.topic(), ':', 2) ~*
        '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      then public.is_game_member(split_part(realtime.topic(), ':', 2)::uuid)
      else false
    end
  );

create or replace function public.broadcast_game_refresh()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_record jsonb;
  v_game_id uuid;
begin
  if tg_op = 'DELETE' then
    v_record := to_jsonb(old);
  else
    v_record := to_jsonb(new);
  end if;

  v_game_id := coalesce(
    (v_record ->> 'game_id')::uuid,
    (v_record ->> 'id')::uuid
  );

  if v_game_id is not null then
    perform realtime.send(
      payload => jsonb_build_object('refresh', true),
      event => 'refresh',
      topic => 'game:' || v_game_id::text,
      private => true
    );
  end if;

  return null;
end;
$$;

revoke all on function public.broadcast_game_refresh() from public, anon, authenticated;

drop trigger if exists games_broadcast_refresh on public.games;
create trigger games_broadcast_refresh
  after insert or update or delete on public.games
  for each row execute function public.broadcast_game_refresh();

drop trigger if exists game_players_broadcast_refresh on public.game_players;
create trigger game_players_broadcast_refresh
  after insert or delete or update of is_alive, role_ready, discussion_ready on public.game_players
  for each row execute function public.broadcast_game_refresh();

drop trigger if exists game_votes_broadcast_refresh on public.game_votes;
create trigger game_votes_broadcast_refresh
  after insert or update or delete on public.game_votes
  for each row execute function public.broadcast_game_refresh();

drop trigger if exists game_events_broadcast_refresh on public.game_events;
create trigger game_events_broadcast_refresh
  after insert or update or delete on public.game_events
  for each row execute function public.broadcast_game_refresh();

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'games'
    ) then
      alter publication supabase_realtime add table public.games;
    end if;
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'game_players'
    ) then
      alter publication supabase_realtime add table public.game_players;
    end if;
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'game_votes'
    ) then
      alter publication supabase_realtime add table public.game_votes;
    end if;
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'game_events'
    ) then
      alter publication supabase_realtime add table public.game_events;
    end if;
  end if;
end;
$$;

create or replace function public.game_story_duration(p_story_key text)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select greatest(8, ceil(t.character_count::numeric / 18)::integer + 3)
  from public.game_story_timing t
  where t.story_key = p_story_key;
$$;

revoke all on function public.game_story_duration(text) from public, anon, authenticated;

create or replace function public.game_winner(p_game_id uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_agents integer;
  v_civilians integer;
begin
  select
    count(*) filter (where p.is_alive and p.role = 'double_agent'),
    count(*) filter (where p.is_alive and p.role = 'civilian')
    into v_agents, v_civilians
    from public.game_players p
    where p.game_id = p_game_id;

  if v_agents = 0 then return 'civilians'; end if;
  if v_agents > 0 and v_civilians = 1 then return 'double_agents'; end if;
  return null;
end;
$$;

revoke all on function public.game_winner(uuid) from public, anon, authenticated;

create or replace function public.cast_demo_day_votes(
  p_game_id uuid,
  p_round_no integer,
  p_vote_stage integer,
  p_candidate_ids uuid[] default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.game_votes (
    game_id, round_no, vote_type, vote_stage, voter_id, target_id
  )
  select p_game_id, p_round_no, 'day', p_vote_stage, voter.user_id, target.user_id
  from public.games g
  join public.game_players voter
    on voter.game_id = g.id and voter.is_bot and voter.is_alive
  cross join lateral (
    select candidate.user_id
    from public.game_players candidate
    where candidate.game_id = g.id
      and candidate.is_alive
      and candidate.user_id <> voter.user_id
      and (g.demo_owner_id is null or candidate.user_id <> g.demo_owner_id)
      and (p_candidate_ids is null or candidate.user_id = any(p_candidate_ids))
    order by random()
    limit 1
  ) target
  where g.id = p_game_id and g.is_demo
  on conflict (game_id, round_no, vote_type, vote_stage, voter_id) do nothing;
end;
$$;

revoke all on function public.cast_demo_day_votes(uuid, integer, integer, uuid[])
  from public, anon, authenticated;

create or replace function public.advance_game_locked(p_game_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_game public.games%rowtype;
  v_now timestamptz := clock_timestamp();
  v_ready integer;
  v_alive integer;
  v_agents integer;
  v_voted integer;
  v_max_votes integer;
  v_top_targets uuid[];
  v_target uuid;
  v_target_name text;
  v_target_role text;
  v_tied_names jsonb;
  v_votes jsonb;
  v_counts jsonb;
  v_result jsonb;
  v_story_key text;
  v_duration integer;
  v_winner text;
begin
  select g.* into v_game
  from public.games g
  where g.id = p_game_id
  for update;

  if not found or v_game.phase = 'game_over' then return false; end if;
  v_now := clock_timestamp();

  if v_game.phase not in ('night', 'game_over')
    and v_game.phase_deadline is not null
    and v_now < v_game.phase_deadline then
    if v_game.phase = 'role_reveal' then
      select count(*) into v_alive from public.game_players p
        where p.game_id = p_game_id and p.is_alive;
      select count(*) into v_ready from public.game_players p
        where p.game_id = p_game_id and p.is_alive and p.role_ready;
      if v_ready < v_alive then return false; end if;
    elsif v_game.phase = 'discussion' then
      select count(*) into v_alive from public.game_players p
        where p.game_id = p_game_id and p.is_alive;
      select count(*) into v_ready from public.game_players p
        where p.game_id = p_game_id and p.is_alive and p.discussion_ready;
      if v_ready < v_alive then return false; end if;
    elsif v_game.phase in ('vote', 'runoff') then
      select count(*) into v_alive from public.game_players p
        where p.game_id = p_game_id and p.is_alive;
      select count(*) into v_voted from public.game_votes v
        where v.game_id = p_game_id
          and v.round_no = v_game.round_no
          and v.vote_type = 'day'
          and v.vote_stage = v_game.vote_stage;
      if v_voted < v_alive then return false; end if;
    elsif v_game.phase = 'story_intro' or v_game.phase = 'story_advance'
      or v_game.phase = 'dawn' or v_game.phase = 'vote_result' then
      return false;
    end if;
  end if;

  if v_game.phase = 'role_reveal' then
    v_story_key := 'intro_1';
    v_duration := public.game_story_duration(v_story_key);
    update public.game_players p set role_ready = true
      where p.game_id = p_game_id and p.is_alive and not p.role_ready;
    update public.games g set
      phase = 'story_intro',
      story_key = v_story_key,
      phase_started_at = v_now,
      phase_deadline = v_now + make_interval(secs => v_duration),
      min_phase_deadline = null,
      updated_at = v_now
    where g.id = p_game_id;
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (p_game_id, v_game.round_no, 'story_intro', 'phase_started');
    return true;
  end if;

  if v_game.phase = 'story_intro' then
    v_story_key := case v_game.story_key
      when 'intro_1' then 'intro_2'
      else 'advance_' || ((v_game.round_no - 1) % 6 + 1)::text
    end;
    v_duration := public.game_story_duration(v_story_key);
    update public.games g set
      phase = case when v_story_key like 'intro_%' then 'story_intro' else 'story_advance' end,
      story_key = v_story_key,
      phase_started_at = v_now,
      phase_deadline = v_now + make_interval(secs => v_duration),
      min_phase_deadline = null,
      updated_at = v_now
    where g.id = p_game_id;
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (
        p_game_id,
        v_game.round_no,
        case when v_story_key like 'intro_%' then 'story_intro' else 'story_advance' end,
        'phase_started'
      );
    return true;
  end if;

  if v_game.phase = 'story_advance' then
    update public.games g set
      phase = 'night',
      phase_started_at = v_now,
      phase_deadline = v_now + interval '45 seconds',
      min_phase_deadline = v_now + interval '15 seconds',
      updated_at = v_now
    where g.id = p_game_id;
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (p_game_id, v_game.round_no, 'night', 'phase_started');
    return true;
  end if;

  if v_game.phase = 'night' then
    select count(*) into v_agents from public.game_players p
      where p.game_id = p_game_id and p.is_alive and p.role = 'double_agent';
    select count(*) into v_voted from public.game_votes v
      where v.game_id = p_game_id and v.round_no = v_game.round_no and v.vote_type = 'night';
    if v_now < v_game.phase_deadline
      and (v_now < v_game.min_phase_deadline or v_voted < v_agents) then
      return false;
    end if;

    if v_voted = 0 then
      select p.user_id, p.display_name into v_target, v_target_name
      from public.game_players p
      where p.game_id = p_game_id and p.is_alive and p.role = 'civilian'
      order by random()
      limit 1;
      v_top_targets := array[v_target];
    else
      select array_agg(s.target_id order by s.target_id), max(s.vote_count)
        into v_top_targets, v_max_votes
      from (
        select v.target_id, count(*)::integer as vote_count
        from public.game_votes v
        where v.game_id = p_game_id and v.round_no = v_game.round_no and v.vote_type = 'night'
        group by v.target_id
      ) s
      where s.vote_count = (
        select max(counted.vote_count)
        from (
          select count(*)::integer as vote_count
          from public.game_votes v
          where v.game_id = p_game_id and v.round_no = v_game.round_no and v.vote_type = 'night'
          group by v.target_id
        ) counted
      );
      select p.user_id, p.display_name into v_target, v_target_name
      from public.game_players p
      where p.game_id = p_game_id
        and p.user_id = v_top_targets[1]
      order by random()
      limit 1;
      if cardinality(v_top_targets) > 1 then
        select p.user_id into v_target
        from public.game_players p
        where p.game_id = p_game_id
          and p.user_id = any(v_top_targets)
        order by random()
        limit 1;
        select p.display_name into v_target_name
        from public.game_players p where p.game_id = p_game_id and p.user_id = v_target;
      end if;
    end if;

    select p.role into v_target_role
      from public.game_players p
      where p.game_id = p_game_id and p.user_id = v_target and p.is_alive;

    if v_target is not null then
      update public.game_players p
        set is_alive = false
        where p.game_id = p_game_id and p.user_id = v_target and p.is_alive;
    end if;

    v_winner := public.game_winner(p_game_id);
    select coalesce(jsonb_agg(jsonb_build_object('user_id', p.user_id, 'display_name', p.display_name)
      order by p.display_name), '[]'::jsonb)
      into v_tied_names
      from public.game_players p
      where p.game_id = p_game_id and p.user_id = any(coalesce(v_top_targets, '{}'::uuid[]));

    v_result := jsonb_build_object(
      'kind', 'night',
      'victim_id', v_target,
      'victim_name', v_target_name,
      'tie_candidates', case when cardinality(v_top_targets) > 1 then v_tied_names else '[]'::jsonb end,
      'random_tie', coalesce(cardinality(v_top_targets) > 1, false),
      'fallback_victim', v_voted = 0,
      'winner', v_winner
    );

    insert into public.game_events (game_id, round_no, phase, event_type, payload)
      values (p_game_id, v_game.round_no, 'dawn', 'night_resolved', v_result);

    update public.games g set
      phase = 'dawn',
      winner = v_winner,
      last_result = v_result,
      phase_started_at = v_now,
      phase_deadline = v_now + interval '10 seconds',
      min_phase_deadline = null,
      updated_at = v_now
    where g.id = p_game_id;
    return true;
  end if;

  if v_game.phase = 'dawn' then
    if v_game.winner is not null then
      update public.games g set
        phase = 'game_over',
        phase_started_at = v_now,
        phase_deadline = null,
        min_phase_deadline = null,
        updated_at = v_now
      where g.id = p_game_id;
    else
      update public.game_players p
        set discussion_ready = v_game.is_demo and p.is_bot
        where p.game_id = p_game_id and p.is_alive;
      update public.games g set
        phase = 'discussion',
        phase_started_at = v_now,
        phase_deadline = v_now + interval '60 seconds',
        min_phase_deadline = null,
        updated_at = v_now
      where g.id = p_game_id;
    end if;
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (
        p_game_id,
        v_game.round_no,
        case when v_game.winner is null then 'discussion' else 'game_over' end,
        'phase_started'
      );
    return true;
  end if;

  if v_game.phase = 'discussion' then
    update public.games g set
      phase = 'vote',
      vote_stage = 1,
      runoff_targets = '{}',
      phase_started_at = v_now,
      phase_deadline = v_now + interval '45 seconds',
      min_phase_deadline = null,
      updated_at = v_now
    where g.id = p_game_id;
    perform public.cast_demo_day_votes(p_game_id, v_game.round_no, 1, null);
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (p_game_id, v_game.round_no, 'vote', 'phase_started');
    return true;
  end if;

  if v_game.phase in ('vote', 'runoff') then
    select count(*) into v_voted from public.game_votes v
      where v.game_id = p_game_id
        and v.round_no = v_game.round_no
        and v.vote_type = 'day'
        and v.vote_stage = v_game.vote_stage;

    v_votes := (
      select coalesce(jsonb_agg(jsonb_build_object(
        'voter_id', v.voter_id,
        'voter_name', voter.display_name,
        'target_id', v.target_id,
        'target_name', target.display_name
      ) order by voter.display_name, target.display_name), '[]'::jsonb)
      from public.game_votes v
      join public.game_players voter on voter.game_id = v.game_id and voter.user_id = v.voter_id
      join public.game_players target on target.game_id = v.game_id and target.user_id = v.target_id
      where v.game_id = p_game_id and v.round_no = v_game.round_no
        and v.vote_type = 'day' and v.vote_stage = v_game.vote_stage
    );

    v_counts := (
      select coalesce(jsonb_agg(jsonb_build_object(
        'target_id', target_id,
        'target_name', target_name,
        'votes', vote_count
      ) order by target_name), '[]'::jsonb)
      from (
        select v.target_id, p.display_name as target_name, count(*)::integer as vote_count
        from public.game_votes v
        join public.game_players p on p.game_id = v.game_id and p.user_id = v.target_id
        where v.game_id = p_game_id and v.round_no = v_game.round_no
          and v.vote_type = 'day' and v.vote_stage = v_game.vote_stage
        group by v.target_id, p.display_name
      ) counts
    );

    v_top_targets := '{}'::uuid[];
    if v_voted > 0 then
      select array_agg(s.target_id order by s.target_id), max(s.vote_count)
        into v_top_targets, v_max_votes
      from (
        select v.target_id, count(*)::integer as vote_count
        from public.game_votes v
        where v.game_id = p_game_id and v.round_no = v_game.round_no
          and v.vote_type = 'day' and v.vote_stage = v_game.vote_stage
        group by v.target_id
      ) s
      where s.vote_count = (
        select max(counted.vote_count)
        from (
          select count(*)::integer as vote_count
          from public.game_votes v
          where v.game_id = p_game_id and v.round_no = v_game.round_no
            and v.vote_type = 'day' and v.vote_stage = v_game.vote_stage
          group by v.target_id
        ) counted
      );
    end if;

    if v_voted > 0 and cardinality(v_top_targets) > 1 and v_game.phase = 'vote' then
      v_result := jsonb_build_object(
        'kind', 'day_tie',
        'vote_stage', 1,
        'votes', v_votes,
        'counts', v_counts,
        'tie_candidates', v_top_targets
      );
      update public.games g set
        phase = 'runoff',
        vote_stage = 2,
        runoff_targets = v_top_targets,
        last_result = v_result,
        phase_started_at = v_now,
        phase_deadline = v_now + interval '45 seconds',
        min_phase_deadline = null,
        updated_at = v_now
      where g.id = p_game_id;
      perform public.cast_demo_day_votes(p_game_id, v_game.round_no, 2, v_top_targets);
      insert into public.game_events (game_id, round_no, phase, event_type, payload)
        values (p_game_id, v_game.round_no, 'runoff', 'day_vote_tie', v_result);
      return true;
    end if;

    if v_voted > 0 then
      if cardinality(v_top_targets) > 1 then
        select p.user_id into v_target
        from public.game_players p
        where p.game_id = p_game_id and p.user_id = any(v_top_targets)
        order by random()
        limit 1;
      else
        v_target := v_top_targets[1];
      end if;
    else
      v_target := null;
    end if;

    if v_target is not null then
      update public.game_players p set is_alive = false
        where p.game_id = p_game_id and p.user_id = v_target and p.is_alive;
      select p.display_name, p.role into v_target_name, v_target_role
        from public.game_players p
        where p.game_id = p_game_id and p.user_id = v_target;
    else
      v_target_name := null;
      v_target_role := null;
    end if;

    v_winner := public.game_winner(p_game_id);
    v_result := jsonb_build_object(
      'kind', 'day_vote',
      'vote_stage', v_game.vote_stage,
      'first_round', case
        when v_game.phase = 'runoff' then v_game.last_result
        else null
      end,
      'votes', v_votes,
      'counts', v_counts,
      'eliminated_id', v_target,
      'eliminated_name', v_target_name,
      'eliminated_role', v_target_role,
      'tie_candidates', case when cardinality(v_top_targets) > 1 then to_jsonb(v_top_targets) else '[]'::jsonb end,
      'random_tie', coalesce(cardinality(v_top_targets) > 1, false),
      'winner', v_winner
    );

    insert into public.game_events (game_id, round_no, phase, event_type, payload)
      values (p_game_id, v_game.round_no, 'vote_result', 'day_vote_resolved', v_result);

    update public.games g set
      phase = 'vote_result',
      winner = v_winner,
      last_result = v_result,
      runoff_targets = '{}',
      phase_started_at = v_now,
      phase_deadline = v_now + interval '10 seconds',
      min_phase_deadline = null,
      updated_at = v_now
    where g.id = p_game_id;
    return true;
  end if;

  if v_game.phase = 'vote_result' then
    if v_game.winner is not null then
      update public.games g set
        phase = 'game_over',
        phase_started_at = v_now,
        phase_deadline = null,
        min_phase_deadline = null,
        updated_at = v_now
      where g.id = p_game_id;
    else
      update public.games g set
        phase = 'story_advance',
        round_no = g.round_no + 1,
        story_key = 'advance_' || ((g.round_no) % 6 + 1)::text,
        phase_started_at = v_now,
        phase_deadline = v_now + make_interval(secs =>
          public.game_story_duration('advance_' || ((g.round_no) % 6 + 1)::text)),
        min_phase_deadline = null,
        updated_at = v_now
      where g.id = p_game_id;
    end if;
    insert into public.game_events (game_id, round_no, phase, event_type)
      values (
        p_game_id,
        v_game.round_no,
        case when v_game.winner is null then 'story_advance' else 'game_over' end,
        'phase_started'
      );
    return true;
  end if;

  return false;
end;
$$;

revoke all on function public.advance_game_locked(uuid) from public, anon, authenticated;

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
  v_game_id uuid;
  v_player_count integer;
  v_agent_count integer;
  v_is_demo boolean;
  v_now timestamptz := clock_timestamp();
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  select l.leader_id, l.status,
    exists (
      select 1 from public.lobby_players p
      where p.lobby_id = l.id
        and p.user_id = l.leader_id
        and p.display_name = 'ADMINBUGTEST2608'
    )
    into v_leader_id, v_status, v_is_demo
    from public.lobbies l where l.id = p_lobby_id for update;
  if not found then raise exception 'This lobby no longer exists.'; end if;
  v_now := clock_timestamp();
  if v_leader_id <> v_user_id then
    return jsonb_build_object('error', 'Only the Party Leader can start the mission.');
  end if;

  select g.id into v_game_id
    from public.games g where g.lobby_id = p_lobby_id;
  if v_status = 'started' and v_game_id is not null then
    return jsonb_build_object('status', 'started', 'game_id', v_game_id);
  end if;
  if v_status <> 'waiting' then
    return jsonb_build_object('error', 'This lobby is no longer waiting.');
  end if;

  perform public.prune_lobby(p_lobby_id);
  select l.leader_id, l.status,
    exists (
      select 1 from public.lobby_players p
      where p.lobby_id = l.id
        and p.user_id = l.leader_id
        and p.display_name = 'ADMINBUGTEST2608'
    )
    into v_leader_id, v_status, v_is_demo
    from public.lobbies l where l.id = p_lobby_id;
  if v_status <> 'waiting' then
    return jsonb_build_object('error', 'This lobby is no longer waiting.');
  end if;
  if v_leader_id <> v_user_id then
    return jsonb_build_object('error', 'Only the Party Leader can start the mission.');
  end if;
  v_now := clock_timestamp();

  select count(*)::integer into v_active_count
    from public.lobby_players p
    where p.lobby_id = p_lobby_id
      and p.last_seen_at >= v_now - interval '60 seconds';
  select count(*)::integer into v_player_count
    from public.lobby_players p where p.lobby_id = p_lobby_id;
  if v_is_demo then
    if v_player_count <> 1 or v_active_count <> 1 then
      return jsonb_build_object('error', 'The solo demo requires only the Party Leader in the lobby.');
    end if;
    v_player_count := v_player_count + 7;
  elsif v_active_count < 7 then
    return jsonb_build_object('error', 'At least 7 online players are needed to start.');
  end if;

  v_agent_count := case
    when v_player_count <= 8 then 1
    when v_player_count <= 10 then 2
    when v_player_count <= 14 then 3
    else 4
  end;

  update public.lobbies l set status = 'started', started_at = v_now
    where l.id = p_lobby_id and l.status = 'waiting';

  insert into public.games (
    lobby_id, phase, round_no, phase_started_at, phase_deadline,
    is_demo, demo_owner_id, updated_at
  ) values (
    p_lobby_id, 'role_reveal', 1, v_now, v_now + interval '60 seconds',
    v_is_demo, case when v_is_demo then v_leader_id else null end, v_now
  ) returning id into v_game_id;

  with ordered_players as (
    select p.user_id, p.display_name,
      row_number() over (order by random()) as role_rank
    from public.lobby_players p
    where p.lobby_id = p_lobby_id
  )
  insert into public.game_players (game_id, user_id, display_name, role)
    select v_game_id, o.user_id, o.display_name,
      case
        when v_is_demo and o.user_id = v_leader_id then 'double_agent'
        when o.role_rank <= v_agent_count then 'double_agent'
        else 'civilian'
      end
    from ordered_players o;

  if v_is_demo then
    insert into public.game_players (
      game_id, user_id, display_name, role, is_bot, role_ready
    )
    select v_game_id, gen_random_uuid(), 'Demo Soldier ' || soldier.number,
      'civilian', true, true
    from generate_series(1, 7) as soldier(number);
  end if;

  insert into public.game_events (game_id, round_no, phase, event_type)
    values (v_game_id, 1, 'role_reveal', 'game_started');

  return jsonb_build_object('status', 'started', 'game_id', v_game_id);
end;
$$;

create or replace function public.create_demo_lobby()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lobby jsonb;
  v_start jsonb;
begin
  if auth.uid() is null then raise exception 'Sign in is required.'; end if;

  v_lobby := public.create_lobby('ADMINBUGTEST2608');
  v_start := public.start_lobby((v_lobby ->> 'lobby_id')::uuid);
  if v_start ->> 'status' is distinct from 'started' then
    raise exception '%', coalesce(v_start ->> 'error', 'The demo game could not be started.');
  end if;

  return v_lobby || jsonb_build_object('demo', true);
end;
$$;

create or replace function public.get_game_state(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_game public.games%rowtype;
  v_lobby_id uuid;
  v_code text;
  v_caller public.game_players%rowtype;
  v_now timestamptz := clock_timestamp();
  v_reveal_roles boolean;
  v_state jsonb;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  select l.id, l.code into v_lobby_id, v_code
    from public.lobbies l where l.code = p_code;
  if not found then raise exception 'This lobby code is invalid.'; end if;

  select g.* into v_game from public.games g where g.lobby_id = v_lobby_id for update;
  if not found then raise exception 'This lobby has not started a game.'; end if;
  if not public.is_game_member(v_game.id) then
    raise exception 'You are not a player in this game.';
  end if;

  perform public.advance_game_locked(v_game.id);
  v_now := clock_timestamp();
  update public.game_players p set last_seen_at = v_now
    where p.game_id = v_game.id and p.user_id = v_user_id;

  select g.* into v_game from public.games g where g.id = v_game.id;
  select p.* into v_caller from public.game_players p
    where p.game_id = v_game.id and p.user_id = v_user_id;

  v_reveal_roles := not v_caller.is_alive or v_game.phase = 'game_over';

  select jsonb_build_object(
    'game_id', v_game.id,
    'lobby_code', v_code,
    'phase', v_game.phase,
    'round', v_game.round_no,
    'story_key', v_game.story_key,
    'vote_stage', v_game.vote_stage,
    'phase_started_at', v_game.phase_started_at,
    'phase_deadline', v_game.phase_deadline,
    'min_phase_deadline', v_game.min_phase_deadline,
    'server_now', v_now,
    'winner', v_game.winner,
    'caller', jsonb_build_object(
      'user_id', v_caller.user_id,
      'display_name', v_caller.display_name,
      'role', v_caller.role,
      'is_alive', v_caller.is_alive,
      'role_ready', v_caller.role_ready,
      'discussion_ready', v_caller.discussion_ready
    ),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'user_id', p.user_id,
        'display_name', p.display_name,
        'is_alive', p.is_alive,
        'online', p.last_seen_at >= v_now - interval '60 seconds',
        'role', case
          when v_reveal_roles
            or (v_caller.is_alive and v_caller.role = 'double_agent' and p.role = 'double_agent')
          then p.role
          else null
        end
      ) order by p.display_name, p.user_id), '[]'::jsonb)
      from public.game_players p where p.game_id = v_game.id
    ),
    'agent_names', case
      when v_reveal_roles or (v_caller.is_alive and v_caller.role = 'double_agent') then (
        select coalesce(jsonb_agg(jsonb_build_object(
          'user_id', p.user_id,
          'display_name', p.display_name,
          'is_alive', p.is_alive
        ) order by p.display_name), '[]'::jsonb)
        from public.game_players p
        where p.game_id = v_game.id and p.role = 'double_agent'
      )
      else '[]'::jsonb
    end,
    'role_ready', (
      select count(*)::integer from public.game_players p
      where p.game_id = v_game.id and p.role_ready
    ),
    'player_count', (
      select count(*)::integer from public.game_players p where p.game_id = v_game.id
    ),
    'discussion_ready', (
      select count(*)::integer from public.game_players p
      where p.game_id = v_game.id and p.is_alive and p.discussion_ready
    ),
    'alive_count', (
      select count(*)::integer from public.game_players p
      where p.game_id = v_game.id and p.is_alive
    ),
    'night_picks', case
      when v_reveal_roles or (v_caller.is_alive and v_caller.role = 'double_agent') then (
        select coalesce(jsonb_agg(jsonb_build_object(
          'voter_id', v.voter_id,
          'voter_name', voter.display_name,
          'target_id', v.target_id,
          'target_name', target.display_name
        ) order by voter.display_name), '[]'::jsonb)
        from public.game_votes v
        join public.game_players voter on voter.game_id = v.game_id and voter.user_id = v.voter_id
        join public.game_players target on target.game_id = v.game_id and target.user_id = v.target_id
        where v.game_id = v_game.id and v.round_no = v_game.round_no and v.vote_type = 'night'
      )
      else '[]'::jsonb
    end,
    'night_targets', case
      when v_game.phase = 'night'
        and v_caller.is_alive
        and v_caller.role = 'double_agent' then (
        select coalesce(jsonb_agg(jsonb_build_object(
          'user_id', p.user_id,
          'display_name', p.display_name
        ) order by p.display_name), '[]'::jsonb)
        from public.game_players p
        where p.game_id = v_game.id and p.is_alive and p.role = 'civilian'
      )
      else '[]'::jsonb
    end,
    'own_night_target', (
      select v.target_id from public.game_votes v
      where v.game_id = v_game.id and v.round_no = v_game.round_no
        and v.vote_type = 'night' and v.voter_id = v_user_id
    ),
    'own_day_target', (
      select v.target_id from public.game_votes v
      where v.game_id = v_game.id and v.round_no = v_game.round_no
        and v.vote_type = 'day' and v.vote_stage = v_game.vote_stage
        and v.voter_id = v_user_id
    ),
    'runoff_candidates', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'user_id', p.user_id,
        'display_name', p.display_name
      ) order by p.display_name), '[]'::jsonb)
      from public.game_players p
      where p.game_id = v_game.id and p.user_id = any(v_game.runoff_targets)
    ),
    'result', case
      when v_game.phase in ('dawn', 'runoff', 'vote_result', 'game_over') then
        case
          when v_game.phase = 'dawn'
            and v_caller.is_alive
            and v_caller.role = 'civilian' then
              v_game.last_result - 'tie_candidates' - 'random_tie' - 'fallback_victim'
          when v_game.phase = 'dawn'
            and v_caller.is_alive
            and v_caller.role = 'double_agent' then
              v_game.last_result
          else v_game.last_result
        end
      else '{}'::jsonb
    end,
    'vote_tally', case
      when v_game.phase in ('runoff', 'vote_result', 'game_over')
        then v_game.last_result -> 'votes'
      else null
    end
  ) into v_state;

  return v_state;
end;
$$;

create or replace function public.ack_role(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;

  perform public.advance_game_locked(p_game_id);
  perform 1 from public.games g where g.id = p_game_id and g.phase = 'role_reveal' for update;
  if not found then return jsonb_build_object('status', 'phase_changed'); end if;

  update public.game_players p set role_ready = true
    where p.game_id = p_game_id and p.user_id = v_user_id and p.is_alive;
  perform public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', 'ready');
end;
$$;

create or replace function public.submit_night_vote(p_game_id uuid, p_round_no integer, p_target_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_game public.games%rowtype;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;

  select g.* into v_game from public.games g where g.id = p_game_id for update;
  if not found then raise exception 'This game no longer exists.'; end if;
  perform public.advance_game_locked(p_game_id);
  select g.* into v_game from public.games g where g.id = p_game_id;
  if v_game.phase <> 'night' or v_game.phase_deadline is null
    or clock_timestamp() >= v_game.phase_deadline then
    return jsonb_build_object('status', 'phase_ended');
  end if;
  if p_round_no is distinct from v_game.round_no then
    return jsonb_build_object('status', 'phase_ended');
  end if;

  if not exists (
    select 1 from public.game_players p
    where p.game_id = p_game_id and p.user_id = v_user_id
      and p.is_alive and p.role = 'double_agent'
  ) then
    raise exception 'Only living Double Agents can choose a night target.';
  end if;
  if not exists (
    select 1 from public.game_players p
    where p.game_id = p_game_id and p.user_id = p_target_id
      and p.is_alive and p.role = 'civilian'
  ) then
    raise exception 'Choose a living Civilian as the night target.';
  end if;

  insert into public.game_votes (game_id, round_no, vote_type, vote_stage, voter_id, target_id)
    values (p_game_id, v_game.round_no, 'night', 1, v_user_id, p_target_id)
    on conflict (game_id, round_no, vote_type, vote_stage, voter_id)
    do update set target_id = excluded.target_id, submitted_at = clock_timestamp();
  perform public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', 'submitted');
end;
$$;

create or replace function public.end_discussion_early(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;

  perform public.advance_game_locked(p_game_id);
  perform 1 from public.games g where g.id = p_game_id and g.phase = 'discussion' for update;
  if not found then return jsonb_build_object('status', 'phase_changed'); end if;

  update public.game_players p set discussion_ready = true
    where p.game_id = p_game_id and p.user_id = v_user_id and p.is_alive;
  if not found then raise exception 'Eliminated players cannot end discussion early.'; end if;
  perform public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', 'ready');
end;
$$;

create or replace function public.submit_day_vote(
  p_game_id uuid,
  p_round_no integer,
  p_vote_stage integer,
  p_target_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_game public.games%rowtype;
  v_allowed boolean;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;

  select g.* into v_game from public.games g where g.id = p_game_id for update;
  if not found then raise exception 'This game no longer exists.'; end if;
  perform public.advance_game_locked(p_game_id);
  select g.* into v_game from public.games g where g.id = p_game_id;
  if v_game.phase not in ('vote', 'runoff') or v_game.phase_deadline is null
    or clock_timestamp() >= v_game.phase_deadline then
    return jsonb_build_object('status', 'phase_ended');
  end if;
  if p_round_no is distinct from v_game.round_no
    or p_vote_stage is distinct from v_game.vote_stage then
    return jsonb_build_object('status', 'phase_ended');
  end if;
  if not exists (
    select 1 from public.game_players p
    where p.game_id = p_game_id and p.user_id = v_user_id and p.is_alive
  ) then
    raise exception 'Eliminated players cannot vote.';
  end if;
  if p_target_id = v_user_id then raise exception 'You cannot vote for yourself.'; end if;
  select exists (
    select 1 from public.game_players p
    where p.game_id = p_game_id and p.user_id = p_target_id and p.is_alive
  ) into v_allowed;
  if v_game.phase = 'runoff' then
    v_allowed := v_allowed and p_target_id = any(v_game.runoff_targets);
  end if;
  if not v_allowed then raise exception 'Choose an eligible living player.'; end if;

  insert into public.game_votes (game_id, round_no, vote_type, vote_stage, voter_id, target_id)
    values (p_game_id, v_game.round_no, 'day', v_game.vote_stage, v_user_id, p_target_id)
    on conflict (game_id, round_no, vote_type, vote_stage, voter_id)
    do update set target_id = excluded.target_id, submitted_at = clock_timestamp();
  perform public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', 'submitted');
end;
$$;

create or replace function public.heartbeat_game(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;

  update public.game_players p set last_seen_at = clock_timestamp()
    where p.game_id = p_game_id and p.user_id = v_user_id;
  perform public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', 'ok');
end;
$$;

create or replace function public.advance_phase(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := auth.uid();
  v_advanced boolean;
begin
  if v_user_id is null then raise exception 'Sign in is required.'; end if;
  if not public.is_game_member(p_game_id) then raise exception 'You are not a player in this game.'; end if;
  v_advanced := public.advance_game_locked(p_game_id);
  return jsonb_build_object('status', case when v_advanced then 'advanced' else 'waiting' end);
end;
$$;

revoke all on function public.start_lobby(uuid) from public, anon, authenticated;
revoke all on function public.create_demo_lobby() from public, anon, authenticated;
revoke all on function public.get_game_state(text) from public, anon, authenticated;
revoke all on function public.ack_role(uuid) from public, anon, authenticated;
revoke all on function public.submit_night_vote(uuid, integer, uuid) from public, anon, authenticated;
revoke all on function public.end_discussion_early(uuid) from public, anon, authenticated;
revoke all on function public.submit_day_vote(uuid, integer, integer, uuid) from public, anon, authenticated;
revoke all on function public.heartbeat_game(uuid) from public, anon, authenticated;
revoke all on function public.advance_phase(uuid) from public, anon, authenticated;

grant execute on function public.start_lobby(uuid) to authenticated;
grant execute on function public.create_demo_lobby() to authenticated;
grant execute on function public.get_game_state(text) to authenticated;
grant execute on function public.ack_role(uuid) to authenticated;
grant execute on function public.submit_night_vote(uuid, integer, uuid) to authenticated;
grant execute on function public.end_discussion_early(uuid) to authenticated;
grant execute on function public.submit_day_vote(uuid, integer, integer, uuid) to authenticated;
grant execute on function public.heartbeat_game(uuid) to authenticated;
grant execute on function public.advance_phase(uuid) to authenticated;
