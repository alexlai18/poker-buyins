-- The tracker is deliberately open: no sign-in to view or record games.
-- The live game now lives only on the phone running it (like the original app) and reaches the
-- database once, on "Confirm & save game", through record_game. Two phones submitting the same
-- night produce two history entries; the same phone retrying produces one.
--
-- Safeguards that don't depend on who is calling stay in place: no direct writes to games or
-- game_players, totals are computed here rather than trusted from the client, and settled games
-- can't be edited. To lock it down again, restore the membership checks in the two helper
-- functions from 20261212000000_init.sql and revoke the anon grants below.

create or replace function private.is_group_member(gid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.groups g where g.id = gid);
$$;

create or replace function private.is_group_admin(gid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.groups g where g.id = gid);
$$;

grant usage on schema private to anon;
grant execute on function private.is_group_member(uuid), private.is_group_admin(uuid) to anon;

grant select on public.groups, public.players, public.games, public.game_players to anon;
grant insert (group_id, name), update (name, is_active) on public.players to anon;
grant select on public.settled_results, public.leaderboard, public.game_summaries to anon;

alter policy groups_select on public.groups to anon, authenticated;
alter policy players_select on public.players to anon, authenticated;
alter policy players_insert on public.players to anon, authenticated;
alter policy players_update on public.players to anon, authenticated;
alter policy games_select on public.games to anon, authenticated;
alter policy game_players_select on public.game_players to anon, authenticated;

-- The shared live game is gone, so its step-by-step functions and the one-active-game rule go too.
update public.games set status = 'cancelled' where status = 'active';
drop index if exists public.games_one_active_per_group;
drop function if exists public.get_active_game(uuid);
drop function if exists public.start_game(uuid);
drop function if exists public.cancel_game(uuid, integer);
drop function if exists public.add_game_player(uuid, integer, uuid);
drop function if exists public.remove_game_player(uuid, integer, uuid);
drop function if exists public.change_buyins(uuid, integer, uuid, integer);
drop function if exists public.set_cashout(uuid, integer, uuid, integer);

-- Now only reachable through record_game.
revoke execute on function public.settle_game(uuid, integer, boolean) from anon, authenticated;

-- p_game_id is generated on the phone when the game starts, which is what makes retries idempotent.
-- p_rows: [{ "player_id": uuid, "buyin_count": int, "cashout_chips": int | null }] in seat order.
-- The game and its participants are inserted and then settled by settle_game in one transaction,
-- so a chip mismatch (without p_force), an unknown player or a duplicate player saves nothing.
create function public.record_game(p_game_id uuid, p_started_at timestamptz, p_rows jsonb, p_force boolean default false)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  grp constant uuid := '00000000-0000-0000-0000-000000000001';
  n integer;
begin
  if exists (select 1 from public.games where id = p_game_id) then
    return private.game_state(p_game_id);
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'no_players';
  end if;
  if jsonb_array_length(p_rows) > 50 then
    raise exception 'too_many_players';
  end if;

  insert into public.games (id, group_id, started_at, created_by)
  values (p_game_id, grp, least(coalesce(p_started_at, now()), now()), auth.uid())
  on conflict (id) do nothing;
  if not found then
    -- A concurrent retry of the same game got there first.
    return private.game_state(p_game_id);
  end if;

  insert into public.game_players (game_id, player_id, player_name_snapshot, seat_order, buyin_count, buyin_amount, cashout_chips)
  select p_game_id, p.id, p.name, e.ord::integer, (e.val->>'buyin_count')::integer, g.buyin_amount, (e.val->>'cashout_chips')::integer
  from jsonb_array_elements(p_rows) with ordinality as e(val, ord)
  join public.players p on p.id = (e.val->>'player_id')::uuid and p.group_id = grp
  cross join public.games g
  where g.id = p_game_id;
  get diagnostics n = row_count;
  if n <> jsonb_array_length(p_rows) then
    raise exception 'player_not_found';
  end if;

  return public.settle_game(p_game_id, 1, p_force);
end;
$$;

revoke all on function public.record_game(uuid, timestamptz, jsonb, boolean) from public;
grant execute on function public.record_game(uuid, timestamptz, jsonb, boolean) to anon, authenticated;
