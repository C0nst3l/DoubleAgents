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
