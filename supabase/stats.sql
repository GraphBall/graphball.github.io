-- Graphball play stats: anonymous events from the website, and views that add them up.
-- Paste all of this into the Supabase SQL editor and press Run. It is safe to run again: running a newer
-- copy over an older one keeps every event and updates the function and the views.
--
-- Each browser gets a random id. No usernames, passwords or IP addresses are stored, and an event
-- only says whether the player was signed in. Browsers that send Do Not Track or Global Privacy
-- Control send nothing. The page can only add events, through gb_log; it cannot read them.
-- The gb_stats_* views are for you: open them in the Table Editor. The page has no access to them.

create table if not exists public.gb_events (
  id        bigint generated always as identity primary key,
  at        timestamptz not null default now(),
  visitor   uuid not null,                          -- random id kept in the player's browser
  kind      text not null,                          -- visit, start, run, solve or hint (checked below)
  level     text,                                   -- level id, e.g. 2-3_cheese (none for a visit)
  chars     int,                                    -- solve: characters used
  medal     smallint,                               -- solve: -1 none, 0 bronze, 1 silver, 2 gold, 3 author
  runs      int,                                    -- run and solve: runs on this level so far, this one included
  secs      real,                                   -- solve: seconds the ball took
  signed_in boolean not null default false
);
-- start: a level was opened. run: Run was pressed on a level (once per level per visit).
alter table public.gb_events drop constraint if exists gb_events_kind_check;
alter table public.gb_events add constraint gb_events_kind_check check (kind in ('visit', 'start', 'run', 'solve', 'hint'));
create index if not exists gb_events_visitor on public.gb_events (visitor, at);
create index if not exists gb_events_at on public.gb_events (at);
alter table public.gb_events enable row level security;
revoke all on public.gb_events from public, anon, authenticated;

-- The one function the page calls. It never raises, so a bad event costs the page nothing.
create or replace function public.gb_log(p_visitor uuid, p_kind text, p_level text default null, p_chars int default null,
  p_medal int default null, p_runs int default null, p_secs real default null, p_signed_in boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if p_visitor is null or p_kind is null or p_kind not in ('visit', 'start', 'run', 'solve', 'hint') then
    return jsonb_build_object('error', 'bad_event');
  end if;
  if p_kind <> 'visit' and (p_level is null or p_level !~ '^[0-9a-z_-]{1,40}$') then
    return jsonb_build_object('error', 'bad_event');
  end if;
  -- keep a runaway or hostile page from filling the database
  if (select count(*) from gb_events where visitor = p_visitor and at > now() - interval '1 minute') >= 60
     or (select count(*) from gb_events where at > now() - interval '1 minute') >= 5000 then
    return jsonb_build_object('error', 'slow_down');
  end if;
  insert into gb_events (visitor, kind, level, chars, medal, runs, secs, signed_in)
  values (p_visitor, p_kind,
          case when p_kind = 'visit' then null else p_level end,
          case when p_chars between 0 and 100000 then p_chars end,
          case when p_medal between -1 and 3 then p_medal end,
          case when p_runs between 0 and 1000000 then p_runs end,
          case when p_secs between 0 and 1000 then p_secs end,
          coalesce(p_signed_in, false));
  return '{}'::jsonb;
end $$;

revoke all on function public.gb_log(uuid, text, text, int, int, int, real, boolean) from public;
grant execute on function public.gb_log(uuid, text, text, int, int, int, real, boolean) to anon, authenticated;

-- The views are dropped and made again, so a newer copy can change their columns. They hold no data.
drop view if exists public.gb_stats_summary, public.gb_stats_daily, public.gb_stats_levels;

-- The headline numbers. pressed_run counts people who pressed Run at least once: real players, not
-- link checkers or crawlers that only open the page. (Run presses are recorded from 24 December 2026.)
create view public.gb_stats_summary with (security_invoker = true) as
select count(distinct visitor)                                                    as players_all_time,
       count(distinct visitor) filter (where at > now() - interval '1 day')        as players_last_24h,
       count(distinct visitor) filter (where at > now() - interval '7 days')       as players_last_7_days,
       count(distinct visitor) filter (where kind = 'run')                         as pressed_run,
       (select count(*) from (select visitor from gb_events group by visitor
                              having count(distinct at::date) > 1) r)              as came_back_another_day,
       count(distinct visitor) filter (where kind = 'solve')                       as solved_at_least_one,
       count(distinct visitor) filter (where kind = 'solve' and level = '6-5_accel') as solved_the_last_level,
       count(*) filter (where kind = 'solve')                                      as solves
from gb_events;

-- One row per day (UTC), newest first.
create view public.gb_stats_daily with (security_invoker = true) as
with firsts as (select visitor, min(at)::date as first_day from gb_events group by visitor)
select e.at::date                                                      as day,
       count(distinct e.visitor)                                       as players,
       count(distinct e.visitor) filter (where f.first_day = e.at::date) as new_players,
       count(distinct e.visitor) filter (where e.kind = 'run')         as pressed_run,
       count(distinct e.visitor) filter (where e.signed_in)            as signed_in_players,
       count(*) filter (where e.kind = 'solve')                        as solves
from gb_events e join firsts f using (visitor)
group by 1 order by 1 desc;

-- One row per level, in game order: how many people reached it, pressed Run on it, solved it, opened the hint,
-- how many runs the first solve took, the shortest solution seen, and each player's best medal.
create view public.gb_stats_levels with (security_invoker = true) as
with per as (
  select level, visitor,
         bool_or(kind = 'run')                       as ran,
         bool_or(kind = 'solve')                     as solved,
         bool_or(kind = 'hint')                      as hinted,
         min(chars) filter (where kind = 'solve')    as best,
         max(medal) filter (where kind = 'solve')    as medal,
         min(runs)  filter (where kind = 'solve')    as runs_to_solve
  from gb_events where level is not null
  group by level, visitor)
select level,
       count(*)                                                                as players,
       count(*) filter (where ran)                                             as pressed_run,
       count(*) filter (where solved)                                          as solved,
       round(100.0 * count(*) filter (where solved) / nullif(count(*), 0))     as solved_pct,
       count(*) filter (where hinted)                                          as opened_hint,
       percentile_cont(0.5) within group (order by runs_to_solve)              as median_runs_to_solve,
       min(best)                                                               as shortest,
       count(*) filter (where medal = 3)                                       as author_medals,
       count(*) filter (where medal = 2)                                       as gold,
       count(*) filter (where medal = 1)                                       as silver,
       count(*) filter (where medal = 0)                                       as bronze
from per group by level order by level;

revoke all on public.gb_stats_summary, public.gb_stats_daily, public.gb_stats_levels from public, anon, authenticated;

notify pgrst, 'reload schema';
