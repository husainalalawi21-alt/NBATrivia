-- Pick the winners: players pick who wins each game of an NBA game day and can
-- predict the final score.
--
-- Picks lock 5 minutes before tip-off (checked here, not on the phone). Points once the game
-- is Final (the same rules as data/picks.js):
--   the right winner 300 · the exact final score +2,000 ·
--   a close score (the right winner and each team within 5 points) +500.
-- Scores reach public.games every 20 minutes during game hours
-- (weekly-update with {"scores": true}).

-- The tip-off time, kept after the status turns into "1st Qtr" / "Final".
alter table public.games add column if not exists tip_at timestamptz;
create or replace function public.games_keep_tip() returns trigger language plpgsql as $$
begin
  if new.status ~ '^\d{4}-\d{2}-\d{2}T' then new.tip_at := new.status::timestamptz;
  elsif tg_op = 'UPDATE' and new.tip_at is null then new.tip_at := old.tip_at;
  end if;
  return new;
end $$;
drop trigger if exists games_keep_tip on public.games;
create trigger games_keep_tip before insert or update on public.games for each row execute function public.games_keep_tip();
update public.games set tip_at = status::timestamptz where tip_at is null and status ~ '^\d{4}-\d{2}-\d{2}T';

create table if not exists public.picks (
  user_id   uuid   not null references auth.users(id) on delete cascade,
  game_id   bigint not null references public.games(id) on delete cascade,
  team_id   int    not null references public.teams(id),
  home_score    int,              -- the predicted final score (both or neither)
  visitor_score int,
  picked_at timestamptz not null default now(),
  primary key (user_id, game_id),
  check ((home_score is null) = (visitor_score is null)),
  check (home_score is null or (home_score between 40 and 200 and visitor_score between 40 and 200 and home_score <> visitor_score))
);
create index if not exists picks_game on public.picks (game_id);
alter table public.picks enable row level security;
drop policy if exists "players read their own picks" on public.picks;
create policy "players read their own picks" on public.picks for select using (auth.uid() = user_id);
grant select on public.picks to authenticated;
grant select, insert, update, delete on public.picks to service_role;

-- A game is open for picks until 5 minutes before tip-off (and never once it's under way, final or postponed).
create or replace function public.pick_open(g public.games) returns boolean language sql stable as $$
  select not g.postponed and g.status ~ '^\d{4}-\d{2}-\d{2}T' and g.status::timestamptz - interval '5 minutes' > now()
$$;

-- make_pick(game, team): pick (or change) the winner of a game that hasn't started.
create or replace function public.make_pick(p_game bigint, p_team int) returns void
language plpgsql security definer set search_path = public as $$
declare g public.games;
begin
  if auth.uid() is null then raise exception 'Sign in to make picks'; end if;
  select * into g from games where id = p_game;
  if not found then raise exception 'No such game'; end if;
  if p_team not in (g.home_team_id, g.visitor_team_id) then raise exception 'Pick one of the two teams'; end if;
  if not pick_open(g) then raise exception 'Picks for this game are locked (5 minutes before tip-off)'; end if;
  -- a predicted score follows the new winner (flipped when it says the other team wins)
  insert into picks (user_id, game_id, team_id) values (auth.uid(), p_game, p_team)
    on conflict (user_id, game_id) do update set team_id = excluded.team_id, picked_at = now(),
      home_score    = case when picks.home_score is not null and (picks.home_score > picks.visitor_score) <> (excluded.team_id = g.home_team_id) then picks.visitor_score else picks.home_score end,
      visitor_score = case when picks.home_score is not null and (picks.home_score > picks.visitor_score) <> (excluded.team_id = g.home_team_id) then picks.home_score else picks.visitor_score end;
end $$;
revoke all on function public.make_pick(bigint, int) from public, anon;
grant execute on function public.make_pick(bigint, int) to authenticated;

-- make_score(game, home, visitor): predict the final score; the higher score is
-- the pick. Nulls remove the score and keep the pick.
create or replace function public.make_score(p_game bigint, p_home int, p_visitor int) returns void
language plpgsql security definer set search_path = public as $$
declare g public.games;
begin
  if auth.uid() is null then raise exception 'Sign in to make picks'; end if;
  select * into g from games where id = p_game;
  if not found then raise exception 'No such game'; end if;
  if not pick_open(g) then raise exception 'Picks for this game are locked (5 minutes before tip-off)'; end if;
  if p_home is null or p_visitor is null then
    update picks set home_score = null, visitor_score = null, picked_at = now() where user_id = auth.uid() and game_id = p_game;
    return;
  end if;
  if p_home = p_visitor then raise exception 'No ties in the NBA: one team has to score more'; end if;
  if p_home not between 40 and 200 or p_visitor not between 40 and 200 then raise exception 'Scores go from 40 to 200'; end if;
  insert into picks (user_id, game_id, team_id, home_score, visitor_score)
    values (auth.uid(), p_game, case when p_home > p_visitor then g.home_team_id else g.visitor_team_id end, p_home, p_visitor)
    on conflict (user_id, game_id) do update set team_id = excluded.team_id, home_score = excluded.home_score,
      visitor_score = excluded.visitor_score, picked_at = now();
end $$;
revoke all on function public.make_score(bigint, int, int) from public, anon;
grant execute on function public.make_score(bigint, int, int) to authenticated;

-- game_day(date): the games of one US game day with each team's record, the
-- signed-in player's pick and how everyone else picked.
create or replace function public.game_day(p_date date)
returns table(game_id bigint, tip timestamptz, status text, period int, postponed boolean, open boolean,
  home_id int, home_abbr text, home_score int, home_w int, home_l int,
  visitor_id int, visitor_abbr text, visitor_score int, visitor_w int, visitor_l int,
  my_pick int, my_home int, my_visitor int, picks int, home_picks int)
language sql stable security definer set search_path = public as $$
  with day as (select * from games where game_date = p_date),
  rec as (
    select t.id,
      count(*) filter (where (g.home_team_id = t.id and g.home_score > g.visitor_score) or (g.visitor_team_id = t.id and g.visitor_score > g.home_score))::int w,
      count(*) filter (where (g.home_team_id = t.id and g.home_score < g.visitor_score) or (g.visitor_team_id = t.id and g.visitor_score < g.home_score))::int l
    from teams t join games g on g.home_team_id = t.id or g.visitor_team_id = t.id
    where g.status = 'Final' and not g.postseason and g.game_date < p_date
      and g.season = (select max(season) from day)
    group by t.id)
  select g.id, g.tip_at, g.status, g.period, g.postponed, pick_open(g),
    h.id, h.abbreviation, g.home_score, coalesce(hr.w, 0), coalesce(hr.l, 0),
    v.id, v.abbreviation, g.visitor_score, coalesce(vr.w, 0), coalesce(vr.l, 0),
    (select pk.team_id from picks pk where pk.user_id = auth.uid() and pk.game_id = g.id),
    (select pk.home_score from picks pk where pk.user_id = auth.uid() and pk.game_id = g.id),
    (select pk.visitor_score from picks pk where pk.user_id = auth.uid() and pk.game_id = g.id),
    (select count(*) from picks pk where pk.game_id = g.id)::int,
    (select count(*) from picks pk where pk.game_id = g.id and pk.team_id = g.home_team_id)::int
  from day g join teams h on h.id = g.home_team_id join teams v on v.id = g.visitor_team_id
  left join rec hr on hr.id = h.id left join rec vr on vr.id = v.id
  order by g.tip_at nulls last, g.id
$$;
grant execute on function public.game_day(date) to anon, authenticated;

-- picks_board(period, team, limit): points from picks (winner 300, exact score
-- +2,000, close score +500); the same points share a rank.
--   period 'today' (the last game day) | 'week' | 'all' · team null = everyone, or a team's fans
create or replace function public.picks_board(p_period text default 'all', p_team text default null, p_limit int default 50)
returns table(rank bigint, user_id uuid, username citext, favorite_team text, value bigint)
language sql stable security definer set search_path = public as $$
  with graded as (
    select p.user_id,
      case when p.team_id = w.winner then 300 else 0 end
      + case when p.home_score is null then 0
             when p.home_score = g.home_score and p.visitor_score = g.visitor_score then 2000
             when p.team_id = w.winner and abs(p.home_score - g.home_score) <= 5 and abs(p.visitor_score - g.visitor_score) <= 5 then 500
             else 0 end as pts
    from picks p join games g on g.id = p.game_id
    cross join lateral (select case when g.home_score > g.visitor_score then g.home_team_id else g.visitor_team_id end as winner) w
    where g.status = 'Final' and g.home_score <> g.visitor_score
      and g.game_date >= case p_period when 'today' then ((now() at time zone 'America/New_York') - interval '1 day')::date
                                       when 'week'  then ((now() at time zone 'America/New_York') - interval '7 days')::date
                                       else '-infinity'::date end
  ), totals as (
    select user_id, sum(pts)::bigint as value from graded group by user_id having sum(pts) > 0
  )
  select rank() over (order by t.value desc), t.user_id, p.username, p.favorite_team, t.value
  from totals t join profiles p on p.id = t.user_id
  where p.username is not null and (p_team is null or p.favorite_team = p_team)
  order by t.value desc, p.username
  limit least(greatest(p_limit, 1), 1000)
$$;
grant execute on function public.picks_board(text, text, int) to anon, authenticated;

-- Scores every 20 minutes while NBA games are on (22:00–09:00 UTC).
create or replace function public.run_scores_update() returns bigint
language sql security definer set search_path = public, extensions as $$
  select net.http_post(
    url := 'https://mvsyneqcohupycyehsvp.supabase.co/functions/v1/weekly-update',
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'nba_cron_secret')),
    body := '{"scores": true}'::jsonb,
    timeout_milliseconds := 60000)
$$;
revoke all on function public.run_scores_update() from public, anon, authenticated;
select cron.unschedule('nba-scores-update') where exists (select 1 from cron.job where jobname = 'nba-scores-update');
select cron.schedule('nba-scores-update', '*/20 0-9,22-23 * * *', 'select public.run_scores_update()');
