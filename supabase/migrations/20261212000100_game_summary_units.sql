-- History detail needs each game's own buy-in and chip rate to reproduce chip counts and transfers.
create or replace view public.game_summaries with (security_invoker = true) as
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
  top.net_result as top_net,
  g.buyin_amount,
  g.chips_per_dollar
from public.games g
left join lateral (
  select gp.player_name_snapshot, gp.net_result
  from public.game_players gp
  where gp.game_id = g.id
  order by gp.net_result desc, gp.seat_order
  limit 1
) top on true
where g.status = 'settled';
