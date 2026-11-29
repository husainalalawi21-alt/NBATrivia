-- Streak leaves the points system and gets its own board; wrong answers in
-- 24 Seconds or Less (mode 'buzz') cost points.
--
-- Points (the main board and each game's board) now come from every game
-- except Streak. Streak is ranked by the longest run instead: each player's
-- best streak in the period; the same length is ranked by who reached it first.
-- In 24 Seconds or Less a wrong answer costs what the question was worth
-- (guessing no longer pays). A player's total never goes below zero.

create or replace function public.points_board(p_period text default 'all', p_mode text default null,
                                               p_team text default null, p_limit int default 50)
returns table(rank bigint, user_id uuid, username citext, favorite_team text, value bigint)
language sql stable security definer set search_path = public as $$
  with firsts as (            -- each question once per player: its first right answer, outside Streak
    select h.user_id, h.question_id, min(h.answered_at) as at
    from question_history h
    where h.correct and h.mode <> 'streak' and (p_mode is null or h.mode = p_mode)
    group by h.user_id, h.question_id
  ), since as (
    select case p_period when 'today' then date_trunc('day', now())
                         when 'week'  then now() - interval '7 days'
                         else '-infinity'::timestamptz end as t
  ), scored as (
    select f.user_id, points_for(q.difficulty) as v
    from firsts f join questions q on q.question_id = f.question_id, since
    where f.at >= since.t
    union all                 -- every wrong answer in 24 Seconds or Less costs the question's points
    select h.user_id, -points_for(q.difficulty)
    from question_history h join questions q on q.question_id = h.question_id, since
    where not h.correct and h.mode = 'buzz' and (p_mode is null or p_mode = 'buzz') and h.answered_at >= since.t
  ), totals as (
    select s.user_id, greatest(0, sum(s.v))::bigint as value from scored s group by s.user_id
  )
  select rank() over (order by t.value desc), t.user_id, p.username, p.favorite_team, t.value
  from totals t join profiles p on p.id = t.user_id
  where p.username is not null and (p_team is null or p.favorite_team = p_team)
  order by t.value desc, p.username
  limit least(greatest(p_limit, 1), 1000)
$$;

-- streak_board(period, team, limit): each player's longest streak.
--   period 'today' | 'week' | 'all' · team null = everyone, or a team id = that team's fans
create or replace function public.streak_board(p_period text default 'all', p_team text default null, p_limit int default 50)
returns table(rank bigint, user_id uuid, username citext, favorite_team text, value int, reached_at timestamptz)
language sql stable security definer set search_path = public as $$
  with best as (
    select distinct on (r.user_id) r.user_id, r.best, r.created_at
    from runs r
    where r.mode = 'streak' and r.best > 0
      and r.created_at >= case p_period when 'today' then date_trunc('day', now())
                                        when 'week'  then now() - interval '7 days'
                                        else '-infinity'::timestamptz end
    order by r.user_id, r.best desc, r.created_at asc
  )
  select row_number() over (order by b.best desc, b.created_at asc), b.user_id, p.username, p.favorite_team, b.best, b.created_at
  from best b join profiles p on p.id = b.user_id
  where p.username is not null and (p_team is null or p.favorite_team = p_team)
  order by b.best desc, b.created_at asc
  limit least(greatest(p_limit, 1), 1000)
$$;

grant execute on function public.streak_board(text, text, int) to anon, authenticated;
