-- Pick the winners: players pick who wins each game of an NBA game day.
--
-- Picks lock at tip-off (checked here, not on the phone). A pick is right when
-- the game is Final and the picked team scored more. Scores reach public.games
-- every 20 minutes during game hours (weekly-update with {"scores": true}).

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
  picked_at timestamptz not null default now(),
  primary key (user_id, game_id)
);
create index if not exists picks_game on public.picks (game_id);
alter table public.picks enable row level security;
drop policy if exists "players read their own picks" on public.picks;
create policy "players read their own picks" on public.picks for select using (auth.uid() = user_id);
grant select on public.picks to authenticated;
grant select, insert, update, delete on public.picks to service_role;

-- A game is open for picks until tip-off (and never once it's under way, final or postponed).
create or replace function public.pick_open(g public.games) returns boolean language sql stable as $$
  select not g.postponed and g.status ~ '^\d{4}-\d{2}-\d{2}T' and g.status::timestamptz > now()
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
  if not pick_open(g) then raise exception 'This game has started: picks are locked'; end if;
  insert into picks (user_id, game_id, team_id) values (auth.uid(), p_game, p_team)
    on conflict (user_id, game_id) do update set team_id = excluded.team_id, picked_at = now();
end $$;
revoke all on function public.make_pick(bigint, int) from public, anon;
grant execute on function public.make_pick(bigint, int) to authenticated;

-- game_day(date): the games of one US game day with each team's record, the
-- signed-in player's pick and how everyone else picked.
create or replace function public.game_day(p_date date)
returns table(game_id bigint, tip timestamptz, status text, period int, postponed boolean, open boolean,
  home_id int, home_abbr text, home_score int, home_w int, home_l int,
  visitor_id int, visitor_abbr text, visitor_score int, visitor_w int, visitor_l int,
  my_pick int, picks int, home_picks int)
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
    (select count(*) from picks pk where pk.game_id = g.id)::int,
    (select count(*) from picks pk where pk.game_id = g.id and pk.team_id = g.home_team_id)::int
  from day g join teams h on h.id = g.home_team_id join teams v on v.id = g.visitor_team_id
  left join rec hr on hr.id = h.id left join rec vr on vr.id = v.id
  order by g.tip_at nulls last, g.id
$$;
grant execute on function public.game_day(date) to anon, authenticated;

-- picks_board(period, team, limit): most right picks; the same number ranks by fewer misses.
--   period 'today' (the last game day) | 'week' | 'all' · team null = everyone, or a team's fans
create or replace function public.picks_board(p_period text default 'all', p_team text default null, p_limit int default 50)
returns table(rank bigint, user_id uuid, username citext, favorite_team text, value bigint, misses bigint)
language sql stable security definer set search_path = public as $$
  with graded as (
    select p.user_id, (p.team_id = case when g.home_score > g.visitor_score then g.home_team_id else g.visitor_team_id end) as won
    from picks p join games g on g.id = p.game_id
    where g.status = 'Final' and g.home_score <> g.visitor_score
      and g.game_date >= case p_period when 'today' then ((now() at time zone 'America/New_York') - interval '1 day')::date
                                       when 'week'  then ((now() at time zone 'America/New_York') - interval '7 days')::date
                                       else '-infinity'::date end
  ), totals as (
    select user_id, count(*) filter (where won) as w, count(*) filter (where not won) as l from graded group by user_id
  )
  select rank() over (order by t.w desc, t.l asc), t.user_id, p.username, p.favorite_team, t.w, t.l
  from totals t join profiles p on p.id = t.user_id
  where p.username is not null and (p_team is null or p.favorite_team = p_team)
  order by t.w desc, t.l asc, p.username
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
