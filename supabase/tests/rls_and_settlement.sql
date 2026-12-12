-- Exercises access rules, record_game and settlement against a real database, then rolls everything back.
-- Run: supabase db query --remote -f supabase/tests/rls_and_settlement.sql
-- Any failed assertion raises an exception, which aborts the script.

begin;

-- The tracker is open: everything below runs as the anon role, i.e. a visitor who never signed in.
-- It checks that games can be recorded without an account and that the safeguards that don't depend
-- on who is calling (no direct table writes, server-side totals, frozen settled games) still hold.
set local role anon;
do $$
declare
  grp constant uuid := '00000000-0000-0000-0000-000000000001';
  a uuid; b uuid; c uuid;
  g1 uuid := gen_random_uuid();
  g2 uuid := gen_random_uuid();
  s jsonb; s2 jsonb;
  lb record;
begin
  -- Player directory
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

  -- No way around record_game
  begin
    insert into public.games (group_id) values (grp);
    raise exception 'FAIL: direct game insert allowed';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.settle_game(g1, 1, true);
    raise exception 'FAIL: settle_game callable directly';
  exception when insufficient_privilege then null;
  end;

  -- Bad submissions save nothing
  begin
    perform public.record_game(g1, now(), '[]'::jsonb, false);
    raise exception 'FAIL: empty game recorded';
  exception when others then
    assert sqlerrm = 'no_players', 'unexpected error: ' || sqlerrm;
  end;
  begin
    perform public.record_game(g1, now(), jsonb_build_array(
      jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 2000),
      jsonb_build_object('player_id', gen_random_uuid(), 'buyin_count', 1, 'cashout_chips', 2000)), false);
    raise exception 'FAIL: unknown player accepted';
  exception when others then
    assert sqlerrm = 'player_not_found', 'unexpected error: ' || sqlerrm;
  end;
  begin
    perform public.record_game(g1, now(), jsonb_build_array(
      jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 2000),
      jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 2000)), false);
    raise exception 'FAIL: player recorded twice in one game';
  exception when unique_violation then null;
  end;
  begin
    perform public.record_game(g1, now(), jsonb_build_array(
      jsonb_build_object('player_id', a, 'buyin_count', -1, 'cashout_chips', 0)), true);
    raise exception 'FAIL: negative buy-ins accepted';
  exception when check_violation then null;
  end;
  -- Pot = 20 + 40 + 0 = $60 = 6,000 chips. Cash 5,500 + 1,000 + blank = 6,500: off by +500.
  begin
    perform public.record_game(g1, now(), jsonb_build_array(
      jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 5500),
      jsonb_build_object('player_id', b, 'buyin_count', 2, 'cashout_chips', 1000),
      jsonb_build_object('player_id', c, 'buyin_count', 0, 'cashout_chips', null)), false);
    raise exception 'FAIL: mismatch recorded without force';
  exception when others then
    assert sqlerrm = 'chip_mismatch', 'unexpected error: ' || sqlerrm;
  end;
  assert (select count(*) from public.games) = 0, 'failed submissions must leave no game behind';

  -- A balanced game
  s := public.record_game(g1, now() - interval '3 hours', jsonb_build_array(
    jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 5000),
    jsonb_build_object('player_id', b, 'buyin_count', 2, 'cashout_chips', 1000),
    jsonb_build_object('player_id', c, 'buyin_count', 0, 'cashout_chips', null)), false);
  assert s->'game'->>'status' = 'settled', 'game should be settled';
  assert (s->'game'->>'chip_check_passed')::boolean, 'chip check should pass';
  assert not (s->'game'->>'force_settled')::boolean, 'not force settled';
  assert (select net_result from public.game_players where game_id = g1 and player_id = a) = 30.00, 'Alice +30';
  assert (select net_result from public.game_players where game_id = g1 and player_id = b) = -30.00, 'Bob -30';
  assert (select net_result from public.game_players where game_id = g1 and player_id = c) = 0.00, 'Cara 0 (blank cash-out = 0)';
  assert (select cashout_amount from public.game_players where game_id = g1 and player_id = a) = 50.00, 'Alice cashed out $50';
  assert (select seat_order from public.game_players where game_id = g1 and player_id = b) = 2, 'seat order follows the list';

  -- Retrying from the same phone (same game id) returns the saved game and records nothing new.
  s2 := public.record_game(g1, now(), jsonb_build_array(
    jsonb_build_object('player_id', a, 'buyin_count', 9, 'cashout_chips', 18000)), true);
  assert s2->'game'->>'settled_at' = s->'game'->>'settled_at', 'retry must return the original game';
  assert (select count(*) from public.settled_results where game_id = g1) = 3, 'exactly three results';
  assert (select count(*) from public.games) = 1, 'retry must not add a game';

  begin
    update public.game_players set buyin_count = 9 where game_id = g1 and player_id = a;
    raise exception 'FAIL: direct participant update allowed';
  exception when insufficient_privilege then null;
  end;

  select * into lb from public.leaderboard where player_id = a;
  assert lb.total_net = 30 and lb.games_played = 1 and lb.win_rate_pct = 100 and lb.biggest_win = 30 and lb.rank = 1,
    'Alice leaderboard row wrong';
  select * into lb from public.leaderboard where player_id = c;
  assert lb.biggest_win = 0 and lb.win_rate_pct = 0 and lb.total_net = 0, 'Cara: break-even, no wins';
  select * into lb from public.leaderboard where player_id = b;
  assert lb.rank = 3 and lb.biggest_win = 0, 'Bob ranks last with no wins';

  -- Second game: "Settle anyway" with a +500 discrepancy.
  s := public.record_game(g2, now(), jsonb_build_array(
    jsonb_build_object('player_id', a, 'buyin_count', 1, 'cashout_chips', 2500)), true);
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

  -- Deactivate: history stays and the name can be reused.
  update public.players set is_active = false where id = c;
  assert (select count(*) from public.settled_results where player_id = c) = 1, 'deactivated keeps history';
  insert into public.players (group_id, name) values (grp, 'cara');

  assert (select count(*) from public.game_summaries) = 2, 'two games in history';
  assert (select sum(buyin_volume) from public.game_summaries) = 80, 'history buy-in volume: 60 + 20';
end $$;
reset role;

rollback;
