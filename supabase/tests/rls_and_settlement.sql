-- Exercises RLS, the game RPCs and settlement against a real database, then rolls everything back.
-- Run: supabase db query --remote -f supabase/tests/rls_and_settlement.sql
-- Any failed assertion raises an exception, which aborts the script.

begin;

-- Fixture users (rolled back at the end).
insert into auth.users (id, aud, role, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'authenticated', 'authenticated', 'admin@test.invalid'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'authenticated', 'authenticated', 'outsider@test.invalid');
insert into public.group_members (group_id, user_id, role) values
  ('00000000-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'admin');

-- Week boundaries: Sunday 23:59:59 vs Monday 00:00:30 in Sydney (AEDT, UTC+11).
do $$ begin
  assert date_trunc('week', '2026-12-13 12:59:59+00'::timestamptz at time zone 'Australia/Sydney')::date = '2026-12-07',
    'Sunday 23:59:59 Sydney should be in week of Mon 7 Dec';
  assert date_trunc('week', '2026-12-13 13:00:30+00'::timestamptz at time zone 'Australia/Sydney')::date = '2026-12-14',
    'Monday 00:00:30 Sydney should start week of Mon 14 Dec';
end $$;

-- ---- anon: no access at all
set local role anon;
do $$ begin
  begin
    perform 1 from public.players;
    raise exception 'FAIL: anon could read players';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from public.leaderboard;
    raise exception 'FAIL: anon could read leaderboard';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.start_game('00000000-0000-0000-0000-000000000001');
    raise exception 'FAIL: anon could call start_game';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

-- ---- signed-in non-member: sees nothing, can write nothing
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"aaaaaaaa-0000-0000-0000-000000000002","role":"authenticated"}', true);
do $$ begin
  assert (select count(*) from public.groups) = 0, 'outsider should not see groups';
  begin
    insert into public.players (group_id, name) values ('00000000-0000-0000-0000-000000000001', 'Intruder');
    raise exception 'FAIL: outsider inserted a player';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.start_game('00000000-0000-0000-0000-000000000001');
    raise exception 'FAIL: outsider started a game';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

-- ---- admin: full game lifecycle
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"aaaaaaaa-0000-0000-0000-000000000001","role":"authenticated"}', true);
do $$
declare
  grp constant uuid := '00000000-0000-0000-0000-000000000001';
  a uuid; b uuid; c uuid;
  s jsonb; gid uuid; v int; gp_a uuid; gp_b uuid; gp_c uuid;
  s2 jsonb; first_settled timestamptz;
  lb record;
begin
  insert into public.players (group_id, name) values (grp, '  Alice  ') returning id into a;
  insert into public.players (group_id, name) values (grp, 'Bob') returning id into b;
  insert into public.players (group_id, name) values (grp, 'Cara') returning id into c;
  assert (select name from public.players where id = a) = 'Alice', 'name should be trimmed';

  begin
    insert into public.players (group_id, name) values (grp, 'alice ');
    raise exception 'FAIL: duplicate name allowed';
  exception when unique_violation then null;
  end;

  begin
    update public.players set group_id = gen_random_uuid() where id = a;
    raise exception 'FAIL: player group changed';
  exception when insufficient_privilege then null;
  end;

  begin
    delete from public.players where id = a;
    raise exception 'FAIL: player hard-deleted';
  exception when insufficient_privilege then null;
  end;

  s := public.start_game(grp);
  gid := (s->'game'->>'id')::uuid;
  assert (public.start_game(grp)->'game'->>'id')::uuid = gid, 'second start_game should return the same active game';

  begin
    insert into public.games (group_id) values (grp);
    raise exception 'FAIL: direct game insert allowed';
  exception when insufficient_privilege then null;
  end;

  v := (s->'game'->>'version')::int;
  s := public.add_game_player(gid, v, a); v := (s->'game'->>'version')::int;
  s := public.add_game_player(gid, v, b); v := (s->'game'->>'version')::int;
  s := public.add_game_player(gid, v, c); v := (s->'game'->>'version')::int;
  assert jsonb_array_length(s->'players') = 3, 'three participants expected';
  assert (s->'players'->0->>'buyin_count')::int = 1, 'new player gets one buy-in';

  begin
    perform public.add_game_player(gid, v, a);
    raise exception 'FAIL: player added twice';
  exception when others then
    assert sqlerrm = 'player_already_in_game', 'unexpected error: ' || sqlerrm;
  end;

  begin
    perform public.change_buyins(gid, v - 1, (s->'players'->0->>'id')::uuid, 1);
    raise exception 'FAIL: stale version accepted';
  exception when others then
    assert sqlerrm = 'stale_game', 'unexpected error: ' || sqlerrm;
  end;

  select id into gp_a from public.game_players where game_id = gid and player_id = a;
  select id into gp_b from public.game_players where game_id = gid and player_id = b;
  select id into gp_c from public.game_players where game_id = gid and player_id = c;

  begin
    update public.game_players set buyin_count = 9 where id = gp_a;
    raise exception 'FAIL: direct participant update allowed';
  exception when insufficient_privilege then null;
  end;

  s := public.change_buyins(gid, v, gp_b, 1); v := (s->'game'->>'version')::int;   -- Bob rebuys: $40
  s := public.change_buyins(gid, v, gp_c, -1); v := (s->'game'->>'version')::int;  -- Cara undo: 0
  s := public.change_buyins(gid, v, gp_c, -1); v := (s->'game'->>'version')::int;  -- undo at 0 stays 0
  assert (select buyin_count from public.game_players where id = gp_c) = 0, 'undo must not go negative';

  -- Pot = 20 + 40 + 0 = $60 = 6,000 chips. Cash 5,500 + 1,000 + blank = 6,500: off by +500.
  s := public.set_cashout(gid, v, gp_a, 5500); v := (s->'game'->>'version')::int;
  s := public.set_cashout(gid, v, gp_b, 1000); v := (s->'game'->>'version')::int;
  begin
    perform public.settle_game(gid, v, false);
    raise exception 'FAIL: mismatch settled without force';
  exception when others then
    assert sqlerrm = 'chip_mismatch', 'unexpected error: ' || sqlerrm;
  end;
  assert (select status from public.games where id = gid) = 'active', 'failed settle must leave game active';
  assert (select count(*) from public.settled_results) = 0, 'no history before settlement';

  s := public.set_cashout(gid, v, gp_a, 5000); v := (s->'game'->>'version')::int;
  s := public.settle_game(gid, v, false);
  assert s->'game'->>'status' = 'settled', 'game should be settled';
  assert (s->'game'->>'chip_check_passed')::boolean, 'chip check should pass';
  assert not (s->'game'->>'force_settled')::boolean, 'not force settled';
  assert (select net_result from public.game_players where id = gp_a) = 30.00, 'Alice +30';
  assert (select net_result from public.game_players where id = gp_b) = -30.00, 'Bob -30';
  assert (select net_result from public.game_players where id = gp_c) = 0.00, 'Cara 0 (blank cash-out = 0)';
  assert (select cashout_amount from public.game_players where id = gp_a) = 50.00, 'Alice cashed out $50';
  first_settled := (s->'game'->>'settled_at')::timestamptz;

  -- Retry after "network failure": same result, nothing double counted.
  s2 := public.settle_game(gid, v, false);
  assert (s2->'game'->>'settled_at')::timestamptz = first_settled, 'retry must return original settlement';
  s2 := public.settle_game(gid, v + 5, true);
  assert (s2->'game'->>'settled_at')::timestamptz = first_settled, 'retry with other args must not resettle';
  assert (select count(*) from public.settled_results where game_id = gid) = 3, 'exactly three results';

  begin
    perform public.change_buyins(gid, (s->'game'->>'version')::int, gp_a, 1);
    raise exception 'FAIL: settled game changed';
  exception when others then
    assert sqlerrm = 'game_not_active', 'unexpected error: ' || sqlerrm;
  end;

  select * into lb from public.leaderboard where player_id = a;
  assert lb.total_net = 30 and lb.games_played = 1 and lb.win_rate_pct = 100 and lb.biggest_win = 30 and lb.rank = 1,
    'Alice leaderboard row wrong';
  select * into lb from public.leaderboard where player_id = c;
  assert lb.biggest_win = 0 and lb.win_rate_pct = 0 and lb.total_net = 0, 'Cara: break-even, no wins';
  select * into lb from public.leaderboard where player_id = b;
  assert lb.rank = 3 and lb.biggest_win = 0, 'Bob ranks last with no wins';

  -- Second game: force settle with a discrepancy, and removing a participant.
  s := public.start_game(grp);
  assert (s->'game'->>'id')::uuid <> gid, 'new game expected after settlement';
  assert jsonb_array_length(s->'players') = 0, 'new game starts empty';
  gid := (s->'game'->>'id')::uuid; v := (s->'game'->>'version')::int;
  s := public.add_game_player(gid, v, a); v := (s->'game'->>'version')::int;
  s := public.add_game_player(gid, v, b); v := (s->'game'->>'version')::int;
  select id into gp_b from public.game_players where game_id = gid and player_id = b;
  s := public.remove_game_player(gid, v, gp_b); v := (s->'game'->>'version')::int;
  assert exists (select 1 from public.players where id = b), 'removed participant keeps profile';
  assert (select count(*) from public.settled_results where player_id = b) = 1, 'removed participant keeps history';

  select id into gp_a from public.game_players where game_id = gid and player_id = a;
  s := public.set_cashout(gid, v, gp_a, 2500); v := (s->'game'->>'version')::int;
  s := public.settle_game(gid, v, true);
  assert (s->'game'->>'force_settled')::boolean, 'force flag stored';
  assert (s->'game'->>'chip_discrepancy')::int = 500, 'discrepancy stored';
  assert not (s->'game'->>'chip_check_passed')::boolean, 'chip check failed';

  select * into lb from public.leaderboard where player_id = a;
  assert lb.total_net = 35 and lb.games_played = 2 and lb.total_buyin = 40 and lb.total_cashout = 75
     and lb.avg_result = 17.50 and lb.biggest_win = 30, 'Alice two-game totals wrong';

  -- Rename after playing: history keeps the old name.
  update public.players set name = 'Alicia' where id = a;
  assert (select count(*) from public.settled_results where player_id = a and player_name_snapshot = 'Alice') = 2,
    'snapshots must not change on rename';
  assert (select name from public.leaderboard where player_id = a) = 'Alicia', 'leaderboard uses current name';

  -- Deactivate: history stays, name can be reused, can't be added to new games.
  update public.players set is_active = false where id = c;
  assert (select count(*) from public.settled_results where player_id = c) = 1, 'deactivated keeps history';
  insert into public.players (group_id, name) values (grp, 'cara');
  s := public.start_game(grp);
  begin
    perform public.add_game_player((s->'game'->>'id')::uuid, (s->'game'->>'version')::int, c);
    raise exception 'FAIL: inactive player added';
  exception when others then
    assert sqlerrm = 'player_inactive', 'unexpected error: ' || sqlerrm;
  end;

  -- Cancel replaces the old reset; cancelled games never count.
  s := public.cancel_game((s->'game'->>'id')::uuid, (s->'game'->>'version')::int);
  assert s->'game'->>'status' = 'cancelled', 'game cancelled';
  assert (select count(*) from public.game_summaries) = 2, 'only settled games in history';
  assert (select games_count from public.weekly_summaries) = 2, 'both games in this week';
  assert (select week_net from public.weekly_player_results where player_id = a) = 35, 'weekly net = sum of game nets';
  assert (select buyin_volume from public.weekly_summaries) = 80, 'week buy-in volume: 60 + 20';

  raise notice 'ALL TESTS PASSED';
end $$;
reset role;

-- Outsider still sees nothing after data exists.
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"aaaaaaaa-0000-0000-0000-000000000002","role":"authenticated"}', true);
do $$ begin
  assert (select count(*) from public.players) = 0, 'outsider sees players';
  assert (select count(*) from public.leaderboard) = 0, 'outsider sees leaderboard';
  assert (select count(*) from public.game_summaries) = 0, 'outsider sees history';
  assert (select count(*) from public.game_players) = 0, 'outsider sees participants';
end $$;
reset role;

rollback;
