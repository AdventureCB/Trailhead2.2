-- ============================================================================
-- CLIPS — don't repeat a member clip to the same person within 3 days
-- ============================================================================
-- Uses the per-user 'view' events already recorded by clip_event(); the
-- one-in-four native slot simply yields nothing once everything eligible
-- has been seen recently. Idempotent.
-- ============================================================================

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
    select c.*, t.label as topic_label, coalesce(t.weight, 1.0) as tw, coalesce(t.explore, false) as t_explore,
      -- Member clips are guaranteed one-in-four (least-viewed first) on top of their rank boost; channel topics keep their own cadence.
      coalesce(t.cadence, case when c.source = 'trailhub' then 4 end) as t_cadence,
      (0.6 * (coalesce(c.watch_ms, 0) / 1000.0 + 8) / (greatest(c.views, 0) * greatest(coalesce(c.duration_s, 30), 5) + 20)
       + 0.4 * (c.likes + 1.0) / (c.views + 10.0)) as engagement,
      1.0 / (1.0 + extract(epoch from (now() - coalesce(c.published_at, c.created_at))) / 86400.0 / 14.0) as fresh
    from public.clips c left join public.clip_topics t on t.key = c.topic_key
    where c.status = 'approved' and (t.key is null or t.enabled)
      and not (c.id = any(coalesce(p_exclude, '{}')))
      -- A member clip is shown to a given person at most once every 3 days
      -- (view events are per user, so this holds across sessions/devices).
      and not (c.source = 'trailhub' and v_uid is not null and exists (
        select 1 from public.clip_events e
        where e.clip_id = c.id and e.user_id = v_uid and e.event = 'view' and e.created_at > now() - interval '3 days'))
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

create index if not exists clip_events_user_view_idx on public.clip_events (user_id, clip_id, created_at desc) where event = 'view';

notify pgrst, 'reload schema';
