-- Poker buy-in tracker: shared players, persistent active game, immutable settled history.
-- All game writes go through the security-definer RPCs below; clients only get SELECT on tables
-- (plus insert/update on players), so a client can never write its own totals or edit a settled game.

create extension if not exists pgcrypto with schema extensions;

create schema if not exists private;
grant usage on schema private to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------

create table public.groups (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table public.group_members (
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('admin', 'member')),
  created_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index group_members_user_idx on public.group_members(user_id);

create table public.players (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id),
  name text not null check (char_length(name) between 1 and 40),
  -- Generated so the duplicate check can't be bypassed by a client sending its own value.
  normalized_name text generated always as (lower(regexp_replace(btrim(name), '\s+', ' ', 'g'))) stored,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
-- Inactive players keep their history but free up the name.
create unique index players_active_name_uq on public.players(group_id, normalized_name) where is_active;

create table public.games (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.groups(id),
  status text not null default 'active' check (status in ('active', 'settled', 'cancelled')),
  started_at timestamptz not null default now(),
  settled_at timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  settled_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- Bumped by every change; mutating RPCs must quote the version they last saw.
  version integer not null default 1,
  chip_check_passed boolean,
  chip_discrepancy integer,
  force_settled boolean not null default false,
  buyin_amount numeric(10,2) not null default 20.00 check (buyin_amount > 0),
  chips_per_dollar integer not null default 100 check (chips_per_dollar > 0),
  check ((status = 'settled') = (settled_at is not null))
);
create unique index games_one_active_per_group on public.games(group_id) where status = 'active';
create index games_settled_idx on public.games(group_id, settled_at desc) where status = 'settled';

create table public.game_players (
  id uuid primary key default gen_random_uuid(),
  game_id uuid not null references public.games(id),
  player_id uuid not null references public.players(id),
  player_name_snapshot text not null,
  -- Order added. The payment calculation breaks ties for "biggest winner" by this order,
  -- so it is kept to reproduce historical transfers exactly.
  seat_order integer not null,
  buyin_count integer not null default 1 check (buyin_count >= 0),
  buyin_amount numeric(10,2) not null,
  cashout_chips integer check (cashout_chips >= 0),
  -- Null while the game is active; written only by settle_game.
  total_buyin numeric(10,2),
  cashout_amount numeric(10,2),
  net_result numeric(10,2),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (game_id, player_id)
);
create index game_players_player_idx on public.game_players(player_id);

insert into public.groups (id, name) values ('00000000-0000-0000-0000-000000000001', 'Poker night');

-- ---------------------------------------------------------------------------------------------
-- Access helpers
-- ---------------------------------------------------------------------------------------------

-- security definer so RLS policies can check membership without recursing into group_members' own policy.
create function private.is_group_member(gid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.group_members m
    where m.group_id = gid and m.user_id = (select auth.uid())
  );
$$;

create function private.is_group_admin(gid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.group_members m
    where m.group_id = gid and m.user_id = (select auth.uid()) and m.role = 'admin'
  );
$$;

revoke all on function private.is_group_member(uuid), private.is_group_admin(uuid) from public;
grant execute on function private.is_group_member(uuid), private.is_group_admin(uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Triggers: tidy names, timestamps, and immutability of finished games
-- ---------------------------------------------------------------------------------------------

create function private.players_before_write() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.name := regexp_replace(btrim(new.name), '\s+', ' ', 'g');
  new.updated_at := now();
  if tg_op = 'UPDATE' and new.group_id <> old.group_id then
    raise exception 'player_group_immutable';
  end if;
  return new;
end;
$$;
create trigger players_before_write before insert or update on public.players
  for each row execute function private.players_before_write();

create function private.games_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'games_cannot_be_deleted';
  end if;
  if old.status <> 'active' then
    raise exception 'game_is_final' using detail = 'Settled and cancelled games cannot be changed.';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger games_guard before update or delete on public.games
  for each row execute function private.games_guard();

create function private.game_players_guard() returns trigger
language plpgsql set search_path = '' as $$
declare
  st text;
begin
  select status into st from public.games where id = coalesce(new.game_id, old.game_id);
  if st is distinct from 'active' then
    raise exception 'game_is_final' using detail = 'Settled and cancelled games cannot be changed.';
  end if;
  if tg_op = 'UPDATE' then
    if new.game_id <> old.game_id or new.player_id <> old.player_id then
      raise exception 'participant_identity_immutable';
    end if;
    new.updated_at := now();
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
create trigger game_players_guard before insert or update or delete on public.game_players
  for each row execute function private.game_players_guard();

-- ---------------------------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------------------------

alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.players enable row level security;
alter table public.games enable row level security;
alter table public.game_players enable row level security;

revoke all on public.groups, public.group_members, public.players, public.games, public.game_players
  from anon, authenticated;
grant select on public.groups, public.group_members, public.players, public.games, public.game_players
  to authenticated;
grant insert (group_id, name), update (name, is_active) on public.players to authenticated;

create policy groups_select on public.groups for select to authenticated
  using ((select private.is_group_member(id)));

create policy group_members_select on public.group_members for select to authenticated
  using (user_id = (select auth.uid()));

create policy players_select on public.players for select to authenticated
  using ((select private.is_group_member(group_id)));
create policy players_insert on public.players for insert to authenticated
  with check ((select private.is_group_admin(group_id)));
create policy players_update on public.players for update to authenticated
  using ((select private.is_group_admin(group_id)))
  with check ((select private.is_group_admin(group_id)));

create policy games_select on public.games for select to authenticated
  using ((select private.is_group_member(group_id)));

create policy game_players_select on public.game_players for select to authenticated
  using (exists (
    select 1 from public.games g
    where g.id = game_id and (select private.is_group_member(g.group_id))
  ));

-- ---------------------------------------------------------------------------------------------
-- Game RPCs (security definer: they check access themselves and are the only write path)
-- ---------------------------------------------------------------------------------------------

create function private.game_state(p_game_id uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'game', to_jsonb(g),
    'players', coalesce((
      select jsonb_agg(to_jsonb(gp) order by gp.seat_order)
      from public.game_players gp where gp.game_id = g.id
    ), '[]'::jsonb)
  )
  from public.games g where g.id = p_game_id;
$$;

-- Locks the game and checks the caller may change it and isn't working from a stale copy.
create function private.lock_active_game(p_game_id uuid, p_version integer) returns public.games
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
begin
  select * into g from public.games where id = p_game_id for update;
  if not found then
    raise exception 'game_not_found';
  end if;
  if not private.is_group_admin(g.group_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if g.status <> 'active' then
    raise exception 'game_not_active' using detail = g.status;
  end if;
  if p_version is distinct from g.version then
    raise exception 'stale_game'
      using detail = format('expected version %s, current version %s', p_version, g.version);
  end if;
  return g;
end;
$$;

create function private.bump_game(p_game_id uuid) returns void
language sql security definer set search_path = '' as $$
  update public.games set version = version + 1 where id = p_game_id;
$$;

create function public.get_active_game(p_group_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  gid uuid;
begin
  if not private.is_group_member(p_group_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select id into gid from public.games where group_id = p_group_id and status = 'active';
  if gid is null then return null; end if;
  return private.game_state(gid);
end;
$$;

-- Returns the existing active game if there is one, so two devices racing to start a game end up in the same game.
create function public.start_game(p_group_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  gid uuid;
begin
  if not private.is_group_admin(p_group_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  select id into gid from public.games where group_id = p_group_id and status = 'active';
  if gid is null then
    insert into public.games (group_id, created_by) values (p_group_id, auth.uid())
    on conflict (group_id) where status = 'active' do nothing
    returning id into gid;
    if gid is null then
      select id into gid from public.games where group_id = p_group_id and status = 'active';
    end if;
  end if;
  return private.game_state(gid);
end;
$$;

-- Replaces the old "clear everything" reset: the abandoned game is kept as cancelled and never counts in stats.
create function public.cancel_game(p_game_id uuid, p_version integer) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
begin
  g := private.lock_active_game(p_game_id, p_version);
  update public.games set status = 'cancelled', version = version + 1 where id = g.id;
  return private.game_state(g.id);
end;
$$;

create function public.add_game_player(p_game_id uuid, p_version integer, p_player_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
  p public.players;
begin
  g := private.lock_active_game(p_game_id, p_version);
  select * into p from public.players where id = p_player_id;
  if not found or p.group_id <> g.group_id then
    raise exception 'player_not_found';
  end if;
  if not p.is_active then
    raise exception 'player_inactive';
  end if;
  if exists (select 1 from public.game_players where game_id = g.id and player_id = p.id) then
    raise exception 'player_already_in_game';
  end if;
  insert into public.game_players (game_id, player_id, player_name_snapshot, seat_order, buyin_count, buyin_amount)
  values (
    g.id, p.id, p.name,
    coalesce((select max(seat_order) from public.game_players where game_id = g.id), 0) + 1,
    1, g.buyin_amount
  );
  perform private.bump_game(g.id);
  return private.game_state(g.id);
end;
$$;

create function public.remove_game_player(p_game_id uuid, p_version integer, p_game_player_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
begin
  g := private.lock_active_game(p_game_id, p_version);
  delete from public.game_players where id = p_game_player_id and game_id = g.id;
  if not found then raise exception 'participant_not_found'; end if;
  perform private.bump_game(g.id);
  return private.game_state(g.id);
end;
$$;

-- p_delta is +1 (rebuy) or -1 (undo). Undo at zero is a no-op, matching the old app.
create function public.change_buyins(p_game_id uuid, p_version integer, p_game_player_id uuid, p_delta integer) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
begin
  if p_delta not in (-1, 1) then raise exception 'invalid_delta'; end if;
  g := private.lock_active_game(p_game_id, p_version);
  update public.game_players
     set buyin_count = greatest(0, buyin_count + p_delta)
   where id = p_game_player_id and game_id = g.id;
  if not found then raise exception 'participant_not_found'; end if;
  perform private.bump_game(g.id);
  return private.game_state(g.id);
end;
$$;

-- Null means "not entered" (counts as 0 at settlement), distinct from an entered 0.
create function public.set_cashout(p_game_id uuid, p_version integer, p_game_player_id uuid, p_chips integer) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
begin
  if p_chips is not null and p_chips < 0 then raise exception 'invalid_cashout'; end if;
  g := private.lock_active_game(p_game_id, p_version);
  update public.game_players set cashout_chips = p_chips
   where id = p_game_player_id and game_id = g.id;
  if not found then raise exception 'participant_not_found'; end if;
  perform private.bump_game(g.id);
  return private.game_state(g.id);
end;
$$;

-- Atomic, idempotent settlement. Re-calling on an already settled game returns the saved result
-- instead of erroring, so retries after a dropped connection are safe.
create function public.settle_game(p_game_id uuid, p_version integer, p_force boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  g public.games;
  n integer;
  pot_chips bigint;
  cash_chips bigint;
  diff integer;
begin
  select * into g from public.games where id = p_game_id for update;
  if not found then raise exception 'game_not_found'; end if;
  if not private.is_group_admin(g.group_id) then
    raise exception 'not_authorized' using errcode = '42501';
  end if;
  if g.status = 'settled' then
    return private.game_state(g.id);
  end if;
  g := private.lock_active_game(p_game_id, p_version);

  select count(*),
         coalesce(sum(round(buyin_count * buyin_amount * g.chips_per_dollar)), 0),
         coalesce(sum(coalesce(cashout_chips, 0)), 0)
    into n, pot_chips, cash_chips
    from public.game_players where game_id = g.id;

  if n = 0 then raise exception 'no_players'; end if;
  diff := (cash_chips - pot_chips)::integer;
  if diff <> 0 and not coalesce(p_force, false) then
    raise exception 'chip_mismatch' using detail = diff::text;
  end if;

  update public.game_players gp
     set player_name_snapshot = p.name,
         total_buyin = gp.buyin_count * gp.buyin_amount,
         cashout_amount = round(coalesce(gp.cashout_chips, 0)::numeric / g.chips_per_dollar, 2),
         net_result = round(coalesce(gp.cashout_chips, 0)::numeric / g.chips_per_dollar, 2)
                      - gp.buyin_count * gp.buyin_amount
    from public.players p
   where p.id = gp.player_id and gp.game_id = g.id;

  update public.games
     set status = 'settled',
         settled_at = now(),
         settled_by = auth.uid(),
         chip_check_passed = (diff = 0),
         chip_discrepancy = diff,
         force_settled = (diff <> 0),
         version = version + 1
   where id = g.id;

  return private.game_state(g.id);
end;
$$;

revoke all on function
  private.game_state(uuid), private.lock_active_game(uuid, integer), private.bump_game(uuid),
  public.get_active_game(uuid), public.start_game(uuid), public.cancel_game(uuid, integer),
  public.add_game_player(uuid, integer, uuid), public.remove_game_player(uuid, integer, uuid),
  public.change_buyins(uuid, integer, uuid, integer), public.set_cashout(uuid, integer, uuid, integer),
  public.settle_game(uuid, integer, boolean)
  from public, anon;
grant execute on function
  public.get_active_game(uuid), public.start_game(uuid), public.cancel_game(uuid, integer),
  public.add_game_player(uuid, integer, uuid), public.remove_game_player(uuid, integer, uuid),
  public.change_buyins(uuid, integer, uuid, integer), public.set_cashout(uuid, integer, uuid, integer),
  public.settle_game(uuid, integer, boolean)
  to authenticated;
revoke all on function private.players_before_write(), private.games_guard(), private.game_players_guard() from public;

-- ---------------------------------------------------------------------------------------------
-- Reporting views (security_invoker so the base tables' RLS applies to whoever queries them)
-- ---------------------------------------------------------------------------------------------

create view public.settled_results with (security_invoker = true) as
select
  gp.id as game_player_id,
  g.id as game_id,
  g.group_id,
  gp.player_id,
  gp.player_name_snapshot,
  gp.seat_order,
  gp.buyin_count,
  gp.buyin_amount,
  gp.total_buyin,
  gp.cashout_chips,
  gp.cashout_amount,
  gp.net_result,
  g.started_at,
  g.settled_at,
  -- date_trunc('week') starts on Monday; converting first makes the boundary Sydney midnight.
  date_trunc('week', g.settled_at at time zone 'Australia/Sydney')::date as week_start
from public.game_players gp
join public.games g on g.id = gp.game_id
where g.status = 'settled';

create view public.leaderboard with (security_invoker = true) as
select
  r.group_id,
  r.player_id,
  p.name,
  p.is_active,
  count(*)::integer as games_played,
  sum(r.net_result) as total_net,
  sum(r.total_buyin) as total_buyin,
  sum(r.cashout_amount) as total_cashout,
  round(sum(r.net_result) / count(*), 2) as avg_result,
  (count(*) filter (where r.net_result > 0))::integer as wins,
  (count(*) filter (where r.net_result < 0))::integer as losses,
  round(100.0 * count(*) filter (where r.net_result > 0) / count(*), 1) as win_rate_pct,
  greatest(max(r.net_result), 0) as biggest_win,
  rank() over (partition by r.group_id order by sum(r.net_result) desc)::integer as rank
from public.settled_results r
join public.players p on p.id = r.player_id
group by r.group_id, r.player_id, p.name, p.is_active;

create view public.weekly_player_results with (security_invoker = true) as
select
  r.group_id,
  r.week_start,
  r.player_id,
  p.name,
  count(*)::integer as games_played,
  sum(r.net_result) as week_net,
  rank() over (partition by r.group_id, r.week_start order by sum(r.net_result) desc)::integer as rank
from public.settled_results r
join public.players p on p.id = r.player_id
group by r.group_id, r.week_start, r.player_id, p.name;

create view public.game_summaries with (security_invoker = true) as
select
  g.id as game_id,
  g.group_id,
  g.started_at,
  g.settled_at,
  date_trunc('week', g.settled_at at time zone 'Australia/Sydney')::date as week_start,
  g.chip_check_passed,
  g.chip_discrepancy,
  g.force_settled,
  (select count(*) from public.game_players gp where gp.game_id = g.id)::integer as player_count,
  (select coalesce(sum(gp.total_buyin), 0) from public.game_players gp where gp.game_id = g.id) as buyin_volume,
  top.player_name_snapshot as top_name,
  top.net_result as top_net
from public.games g
left join lateral (
  select gp.player_name_snapshot, gp.net_result
  from public.game_players gp
  where gp.game_id = g.id
  order by gp.net_result desc, gp.seat_order
  limit 1
) top on true
where g.status = 'settled';

create view public.weekly_summaries with (security_invoker = true) as
select
  group_id,
  week_start,
  (week_start + 6) as week_end,
  count(*)::integer as games_count,
  sum(buyin_volume) as buyin_volume
from public.game_summaries
group by group_id, week_start;

revoke all on public.settled_results, public.leaderboard, public.weekly_player_results,
  public.game_summaries, public.weekly_summaries from anon, authenticated;
grant select on public.settled_results, public.leaderboard, public.weekly_player_results,
  public.game_summaries, public.weekly_summaries to authenticated;
