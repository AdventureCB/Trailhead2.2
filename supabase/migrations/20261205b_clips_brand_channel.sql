-- ============================================================================
-- CLIPS — channel topics with a feed cadence (Lone Peak Overland Shorts)
-- ============================================================================
-- A topic can be a CHANNEL instead of a search: `channel_handle` /
-- `channel_id` make the pull fetch that channel's Shorts (no keywords, no
-- blocked words). `cadence` = "one of these every N slots" in the feed —
-- shown semi-regularly regardless of engagement, never more often than that,
-- and rotated so the same clip doesn't repeat. Kyle: brand clips should be
-- present but not pushed. Idempotent.
-- ============================================================================

alter table public.clip_topics add column if not exists channel_handle text;
alter table public.clip_topics add column if not exists channel_id text;
alter table public.clip_topics add column if not exists cadence int check (cadence is null or cadence between 3 and 50);

insert into public.clip_topics (key, label, terms, channel_handle, cadence, sort_order, weight)
values ('lone_peak', 'Lone Peak Overland', '{}', '@lonepeakoverland', 7, 0, 1.0)
on conflict (key) do update set channel_handle = coalesce(public.clip_topics.channel_handle, excluded.channel_handle), cadence = coalesce(public.clip_topics.cadence, excluded.cadence);

-- Feed: cadence topics are pulled out of the ranked pool and interleaved at
-- fixed positions (cadence, 2·cadence, …), least-recently-viewed first.
create or replace function public.clips_feed(p_limit int default 20, p_exclude uuid[] default '{}')
returns table (
  id uuid, source text, source_id text, title text, channel text, channel_url text, thumb_url text, media_url text,
  duration_s int, topic_key text, topic_label text, post_id uuid, likes int, views int, liked boolean, score numeric, explore boolean
)
language plpgsql stable security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_uid uuid := auth.uid(); v_n int := greatest(1, least(coalesce(p_limit, 20), 60));
begin
  if not public.clips_viewer_allowed() then return; end if;
  return query
  with base as (
    select c.*, t.label as topic_label, coalesce(t.weight, 1.0) as tw, coalesce(t.explore, false) as t_explore, t.cadence as t_cadence,
      (0.6 * (coalesce(c.watch_ms, 0) / 1000.0 + 8) / (greatest(c.views, 0) * greatest(coalesce(c.duration_s, 30), 5) + 20)
       + 0.4 * (c.likes + 1.0) / (c.views + 10.0)) as engagement,
      1.0 / (1.0 + extract(epoch from (now() - coalesce(c.published_at, c.created_at))) / 86400.0 / 14.0) as fresh
    from public.clips c left join public.clip_topics t on t.key = c.topic_key
    where c.status = 'approved' and (t.key is null or t.enabled)
      and not (c.id = any(coalesce(p_exclude, '{}')))
  ),
  scored as (
    select b.*,
      ((0.25 + least(b.engagement, 1.5)) * least(greatest(b.tw, 0.3), 2.0) * (0.5 + b.fresh) * case when b.source = 'trailhub' then 1.6 else 1.0 end
        * (0.9 + random() * 0.2)) as score
    from base b
  ),
  main as (select s.*, false as is_explore, row_number() over (order by s.score desc) rn from scored s where s.t_cadence is null),
  explore as (select s.*, true as is_explore, row_number() over (order by random()) rn from scored s where s.t_cadence is null and (s.t_explore or s.views < 5)),
  ranked as (
    select * from (
      select p.*, row_number() over (order by case when p.is_explore then 1 else 0 end, p.score desc) pos
      from (select distinct on (id) * from (select * from main where rn <= v_n union all select * from explore where rn <= greatest(1, v_n / 5)) u order by id, is_explore desc) p
    ) x where pos <= v_n
  ),
  brand as (
    -- one per cadence topic per slot; least-viewed / oldest-shown first, with jitter
    select s.*, false as is_explore, (row_number() over (order by s.views asc, random())) * s.t_cadence as pos
    from scored s where s.t_cadence is not null
  ),
  merged as (
    select r.id, r.source, r.source_id, r.title, r.channel, r.channel_url, r.thumb_url, r.media_url, r.duration_s, r.topic_key, r.topic_label, r.post_id, r.likes, r.views, r.score, r.is_explore,
           -- shift ranked rows past the brand slots that precede them
           (r.pos + (select count(*) from brand b where b.pos <= r.pos + (select count(*) from brand b2 where b2.pos <= r.pos)))::numeric as ord
    from ranked r
    union all
    select b.id, b.source, b.source_id, b.title, b.channel, b.channel_url, b.thumb_url, b.media_url, b.duration_s, b.topic_key, b.topic_label, b.post_id, b.likes, b.views, b.score, false,
           b.pos - 0.5 as ord
    from brand b where b.pos <= v_n
  )
  select m.id, m.source, m.source_id, m.title, m.channel, m.channel_url, m.thumb_url, m.media_url, m.duration_s, m.topic_key, m.topic_label, m.post_id, m.likes, m.views,
         exists (select 1 from public.clip_likes l where l.clip_id = m.id and l.user_id = v_uid) as liked,
         round(m.score::numeric, 4), m.is_explore
  from merged m
  order by m.ord
  limit v_n;
end; $$;
grant execute on function public.clips_feed(int, uuid[]) to authenticated;

-- Stats RPC exposes the new columns.
drop function if exists public.admin_clip_topic_stats();
create or replace function public.admin_clip_topic_stats()
returns table (key text, label text, terms text[], blocked_words text[], weight numeric, explore boolean, enabled boolean, pull_budget int, last_pulled_at timestamptz,
               channel_handle text, channel_id text, cadence int,
               clips_total bigint, clips_rejected bigint, views_14d bigint, likes_14d bigint, avg_watch_pct numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  select t.key, t.label, t.terms, t.blocked_words, t.weight, t.explore, t.enabled, t.pull_budget, t.last_pulled_at, t.channel_handle, t.channel_id, t.cadence,
    (select count(*) from public.clips c where c.topic_key = t.key),
    (select count(*) from public.clips c where c.topic_key = t.key and c.status = 'rejected'),
    (select count(*) from public.clip_events e join public.clips c on c.id = e.clip_id where c.topic_key = t.key and e.event = 'view' and e.created_at > now() - interval '14 days'),
    (select count(*) from public.clip_events e join public.clips c on c.id = e.clip_id where c.topic_key = t.key and e.event = 'like' and e.created_at > now() - interval '14 days'),
    (select round(100 * least(1.0, coalesce(sum(e.ms) filter (where e.event = 'watch'), 0) / 1000.0 / nullif(count(e.id) filter (where e.event = 'view') * coalesce(avg(c.duration_s), 30), 0)), 1)
       from public.clip_events e join public.clips c on c.id = e.clip_id where c.topic_key = t.key and e.created_at > now() - interval '14 days')
  from public.clip_topics t
  where public.is_admin(auth.uid())
  order by t.sort_order;
$$;
grant execute on function public.admin_clip_topic_stats() to authenticated;

notify pgrst, 'reload schema';
