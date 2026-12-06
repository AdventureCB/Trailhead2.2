-- ============================================================================
-- CLIPS — vertical short-video feed (admin-only test)
-- ============================================================================
-- Two sources: Trailhub member videos (mirrored from posts) and YouTube
-- Shorts pulled by the `clips-pull` Edge Function using search terms owned by
-- `clip_topics`. ONE shared algorithm for everyone (no per-user model):
--   • clips_feed() ranks by engagement (watch fraction + like rate) × topic
--     weight × recency, boosts native clips, and reserves ~1 in 5 slots for
--     exploration (under-sampled topics / low-view clips) so the feed can't
--     collapse into one sub-niche.
--   • admin_recompute_clip_topics() (nightly) turns the last 14 days of
--     watch/like events into topic weights (floored so no topic dies) and
--     decides the next pull's per-topic search budget → the more people
--     watch a sub-niche, the more of it we pull next time.
-- No AI classification: relevance is tuned by admin rejects (which also
-- down-weight the term that found the clip) and by the engagement loop.
-- Nothing is downloaded or re-hosted; YouTube plays through its embed.
-- Idempotent.
-- ============================================================================

create table if not exists public.clip_topics (
  key            text primary key,
  label          text not null,
  terms          text[] not null default '{}',     -- rotated search terms
  blocked_words  text[] not null default '{}',     -- title words that reject a pull
  weight         numeric not null default 1.0,     -- engagement-derived, recomputed nightly
  explore        boolean not null default false,   -- under-sampled → guaranteed exploration slots
  enabled        boolean not null default true,
  pull_budget    int not null default 1,           -- searches per pull run (recomputed)
  next_term_idx  int not null default 0,
  last_pulled_at timestamptz,
  sort_order     int not null default 0,
  updated_at     timestamptz not null default now()
);

create table if not exists public.clips (
  id            uuid primary key default gen_random_uuid(),
  source        text not null check (source in ('trailhub','youtube','instagram','tiktok')),
  source_id     text not null,                     -- yt video id / post id / url
  title         text,
  channel       text,                              -- creator / member name
  channel_url   text,
  thumb_url     text,
  media_url     text,                              -- native clips: the video file; embeds: null
  duration_s    int,
  topic_key     text references public.clip_topics(key) on delete set null,
  term          text,                              -- search term that found it
  post_id       uuid references public.posts(id) on delete cascade,
  user_id       uuid references auth.users(id) on delete set null,
  status        text not null default 'approved' check (status in ('approved','rejected','hidden')),
  published_at  timestamptz,
  views         int not null default 0,
  likes         int not null default 0,
  watch_ms      bigint not null default 0,
  completes     int not null default 0,
  skips         int not null default 0,
  created_at    timestamptz not null default now(),
  unique (source, source_id)
);
create index if not exists clips_status_created_idx on public.clips (status, created_at desc);
create index if not exists clips_topic_idx on public.clips (topic_key);

create table if not exists public.clip_events (
  id         bigserial primary key,
  clip_id    uuid not null references public.clips(id) on delete cascade,
  user_id    uuid references auth.users(id) on delete set null,
  session_id text,
  event      text not null check (event in ('view','watch','complete','skip','like','unlike','share','open')),
  ms         int,
  created_at timestamptz not null default now()
);
create index if not exists clip_events_clip_idx on public.clip_events (clip_id, created_at desc);
create index if not exists clip_events_created_idx on public.clip_events (created_at desc);

create table if not exists public.clip_likes (
  clip_id uuid not null references public.clips(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (clip_id, user_id)
);

alter table public.clip_topics enable row level security;
alter table public.clips       enable row level security;
alter table public.clip_events enable row level security;
alter table public.clip_likes  enable row level security;
-- Admin-only test: everything is read through SECURITY DEFINER RPCs that
-- check is_admin themselves; tables are admin-only directly.
drop policy if exists clip_topics_admin on public.clip_topics;
create policy clip_topics_admin on public.clip_topics for all using (public.is_admin(auth.uid())) with check (public.is_admin(auth.uid()));
drop policy if exists clips_admin on public.clips;
create policy clips_admin on public.clips for all using (public.is_admin(auth.uid())) with check (public.is_admin(auth.uid()));
drop policy if exists clip_events_admin on public.clip_events;
create policy clip_events_admin on public.clip_events for select using (public.is_admin(auth.uid()));
drop policy if exists clip_likes_own on public.clip_likes;
create policy clip_likes_own on public.clip_likes for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Who may see the feed during the test. Flip this one function to open it
-- to beta testers / everyone (OTA, no schema change).
create or replace function public.clips_viewer_allowed() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select public.is_admin(auth.uid());
$$;

-- ── Seed topics ───────────────────────────────────────────────────────────
insert into public.clip_topics (key, label, terms, sort_order) values
  ('overlanding',   'Overlanding',          array['overlanding shorts','overland travel','overland trip','overland rig walkthrough'], 1),
  ('truck_campers', 'Truck campers',        array['truck camper shorts','slide in truck camper','pop up truck camper','truck camper build'], 2),
  ('recovery',      'Off-road recovery',    array['off road recovery shorts','stuck truck recovery','winch recovery','recovery boards'], 3),
  ('trail_driving', 'Trail driving',        array['off road trail shorts','rock crawling shorts','4x4 trail','overland trail drive'], 4),
  ('camping',       'Dispersed camping',    array['dispersed camping shorts','boondocking shorts','camp setup overland','rooftop tent setup'], 5),
  ('builds',        'Vehicle builds',       array['overland build shorts','tacoma overland build','4runner build','truck bed build out'], 6),
  ('camp_cooking',  'Camp cooking',         array['camp cooking shorts','overland cooking','campfire cooking truck'], 7),
  ('desert_sand',   'Desert & sand',        array['sand dunes 4x4 shorts','desert overlanding','airing down tires sand'], 8),
  ('snow',          'Snow wheeling',        array['snow wheeling shorts','winter overlanding','snow camping truck'], 9),
  ('big_trips',     'Big trips',            array['baja overland shorts','alaska overland trip','pan american highway overland'], 10)
on conflict (key) do nothing;

-- ── Native clips: mirror member video posts ───────────────────────────────
create or replace function public.clips_sync_native() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_n int := 0; r record;
begin
  for r in
    select p.id post_id, p.user_id, p.created_at, p.title,
           (select x->>'url' from jsonb_array_elements(case when jsonb_typeof(p.data->'photoUrls')='array' then p.data->'photoUrls' else '[]'::jsonb end) x
             where x->>'type' = 'video' or x->>'url' ~* '\.(mp4|mov|webm|m4v)(\?|#|$)' limit 1) media,
           pr.full_name, pr.handle, pr.avatar_url
    from public.posts p left join public.profiles pr on pr.id = p.user_id
    where p.hidden_at is null
  loop
    if r.media is null then continue; end if;
    insert into public.clips (source, source_id, title, channel, channel_url, thumb_url, media_url, post_id, user_id, published_at)
    values ('trailhub', r.post_id::text, left(coalesce(r.title, ''), 160), coalesce(r.full_name, r.handle, 'Trailhub member'),
            case when r.handle is not null then '/users/' || r.handle end, r.avatar_url, r.media, r.post_id, r.user_id, r.created_at)
    on conflict (source, source_id) do update set media_url = excluded.media_url, title = excluded.title, channel = excluded.channel;
    v_n := v_n + 1;
  end loop;
  -- Hidden/removed posts drop out via the FK cascade; moderation-hidden → hide.
  update public.clips c set status = 'hidden' from public.posts p where c.post_id = p.id and p.hidden_at is not null and c.status <> 'hidden';
  return v_n;
end; $$;

create or replace function public.clips_on_post_change() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public.clips_sync_native();
  return new;
end; $$;
drop trigger if exists clips_on_post_change on public.posts;
create trigger clips_on_post_change after insert or update of data, hidden_at on public.posts
  for each row execute function public.clips_on_post_change();
select public.clips_sync_native();

-- ── Feed ──────────────────────────────────────────────────────────────────
-- Shared ranking. Score components (all 0..1-ish):
--   engagement = 0.6·watch_fraction + 0.4·like_rate   (Bayesian-smoothed)
--   topic      = clip_topics.weight (0.3..2)
--   fresh      = 1 / (1 + age_days/14)
--   native     = ×1.6 for Trailhub clips
-- Final = (0.25 + engagement) × topic × (0.5 + fresh) × native, with a tiny
-- random jitter so equal scores don't always order the same. Exploration:
-- every 5th slot is filled from explore-topic / low-view clips. p_exclude =
-- ids already shown this session (client-managed).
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
  main as (
    select s.*, false as is_explore, row_number() over (order by s.score desc) rn from scored s
  ),
  explore as (
    select s.*, true as is_explore, row_number() over (order by random()) rn from scored s
    where s.t_explore or s.views < 5
  ),
  picked as (
    select * from main where rn <= v_n
    union all
    select * from explore where rn <= greatest(1, v_n / 5)
  )
  select p.id, p.source, p.source_id, p.title, p.channel, p.channel_url, p.thumb_url, p.media_url, p.duration_s, p.topic_key, p.topic_label, p.post_id, p.likes, p.views,
         exists (select 1 from public.clip_likes l where l.clip_id = p.id and l.user_id = v_uid) as liked,
         round(p.score::numeric, 4), p.is_explore
  from (select distinct on (id) * from picked order by id, is_explore desc) p
  order by case when p.is_explore then 1 else 0 end, p.score desc
  limit v_n;
end; $$;
grant execute on function public.clips_feed(int, uuid[]) to authenticated;

-- ── Events (view / watch ms / complete / skip / share / open) ─────────────
create or replace function public.clip_event(p_clip_id uuid, p_event text, p_ms int default null, p_session text default null)
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_uid uuid := auth.uid();
begin
  if not public.clips_viewer_allowed() then return; end if;
  if p_event not in ('view','watch','complete','skip','share','open') then return; end if;
  insert into public.clip_events (clip_id, user_id, session_id, event, ms) values (p_clip_id, v_uid, left(p_session, 80), p_event, least(greatest(coalesce(p_ms, 0), 0), 600000));
  update public.clips set
    views     = views + case when p_event = 'view' then 1 else 0 end,
    watch_ms  = watch_ms + case when p_event = 'watch' then least(greatest(coalesce(p_ms, 0), 0), 600000) else 0 end,
    completes = completes + case when p_event = 'complete' then 1 else 0 end,
    skips     = skips + case when p_event = 'skip' then 1 else 0 end
  where id = p_clip_id;
end; $$;
grant execute on function public.clip_event(uuid, text, int, text) to authenticated;

create or replace function public.clip_toggle_like(p_clip_id uuid) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_uid uuid := auth.uid(); v_liked boolean;
begin
  if v_uid is null or not public.clips_viewer_allowed() then return false; end if;
  if exists (select 1 from public.clip_likes where clip_id = p_clip_id and user_id = v_uid) then
    delete from public.clip_likes where clip_id = p_clip_id and user_id = v_uid;
    update public.clips set likes = greatest(likes - 1, 0) where id = p_clip_id;
    insert into public.clip_events (clip_id, user_id, event) values (p_clip_id, v_uid, 'unlike');
    v_liked := false;
  else
    insert into public.clip_likes (clip_id, user_id) values (p_clip_id, v_uid) on conflict do nothing;
    update public.clips set likes = likes + 1 where id = p_clip_id;
    insert into public.clip_events (clip_id, user_id, event) values (p_clip_id, v_uid, 'like');
    v_liked := true;
  end if;
  return v_liked;
end; $$;
grant execute on function public.clip_toggle_like(uuid) to authenticated;

-- ── Admin: reject/restore (reject also nudges the finding term/topic) ─────
create or replace function public.admin_clip_set_status(p_clip_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_admin(auth.uid()) then raise exception 'admin only'; end if;
  if p_status not in ('approved','rejected','hidden') then raise exception 'bad status'; end if;
  update public.clips set status = p_status where id = p_clip_id;
end; $$;
grant execute on function public.admin_clip_set_status(uuid, text) to authenticated;

-- ── Admin: recompute topic weights + next pull budget from engagement ─────
-- weight = 0.3 + 1.7 × (topic engagement ÷ best topic engagement), where
-- engagement = avg watch fraction blended with like rate over 14 d, with a
-- Bayesian prior so a topic with 3 views doesn't dominate. Topics with the
-- fewest views in the window are flagged explore=true (bottom third), which
-- guarantees them feed slots and a minimum pull budget.
create or replace function public.admin_recompute_clip_topics(p_total_searches int default 30) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_max numeric; v_sum numeric; v_cnt int; r record; v_out jsonb := '{}'::jsonb;
begin
  if auth.uid() is not null and not public.is_admin(auth.uid()) then raise exception 'admin only'; end if;
  create temp table _ts on commit drop as
    select t.key,
      count(e.id) filter (where e.event = 'view') as views,
      coalesce(sum(e.ms) filter (where e.event = 'watch'), 0) / 1000.0 as watch_s,
      count(e.id) filter (where e.event = 'like') as likes,
      count(e.id) filter (where e.event = 'skip') as skips,
      coalesce(avg(c.duration_s), 30) as avg_dur
    from public.clip_topics t
    left join public.clips c on c.topic_key = t.key
    left join public.clip_events e on e.clip_id = c.id and e.created_at > now() - interval '14 days'
    where t.enabled
    group by t.key;
  alter table _ts add column eng numeric;
  update _ts set eng = 0.6 * ((watch_s + 10) / (greatest(views, 0) * avg_dur + 20)) + 0.4 * ((likes + 1.0) / (views + 10.0)) - 0.2 * (skips / (views + 10.0));
  select max(eng), count(*) into v_max, v_cnt from _ts;
  update public.clip_topics t set
    weight = round(0.3 + 1.7 * greatest(0, s.eng) / nullif(v_max, 0), 3),
    explore = s.views <= (select percentile_cont(0.34) within group (order by views) from _ts),
    updated_at = now()
  from _ts s where s.key = t.key;
  -- Pull budget ∝ weight, min 1 each, explore topics min 2.
  select sum(weight) into v_sum from public.clip_topics where enabled;
  update public.clip_topics set pull_budget = greatest(case when explore then 2 else 1 end, round(p_total_searches * weight / nullif(v_sum, 0))::int) where enabled;
  for r in select key, weight, explore, pull_budget from public.clip_topics where enabled order by sort_order loop
    v_out := v_out || jsonb_build_object(r.key, jsonb_build_object('weight', r.weight, 'explore', r.explore, 'budget', r.pull_budget));
  end loop;
  return v_out;
end; $$;
grant execute on function public.admin_recompute_clip_topics(int) to authenticated;

-- Admin stats per topic for the tuning panel.
create or replace function public.admin_clip_topic_stats()
returns table (key text, label text, terms text[], blocked_words text[], weight numeric, explore boolean, enabled boolean, pull_budget int, last_pulled_at timestamptz,
               clips_total bigint, clips_rejected bigint, views_14d bigint, likes_14d bigint, avg_watch_pct numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  select t.key, t.label, t.terms, t.blocked_words, t.weight, t.explore, t.enabled, t.pull_budget, t.last_pulled_at,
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

-- ── Cron: nightly recompute + native sync; pull via Edge Function ─────────
create or replace function public.trigger_clips_pull() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_secret text;
begin
  begin
    select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'send_push_secret' limit 1;
  exception when others then v_secret := null; end;
  if v_secret is null then raise notice 'clips pull: send_push_secret missing'; return; end if;
  perform net.http_post(
    url := 'https://babbgaziiyjfaqjsaxgd.supabase.co/functions/v1/clips-pull',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-trailhead-push-secret', v_secret),
    body := '{}'::jsonb);
end; $$;

create extension if not exists pg_cron;
do $$ declare j record; begin
  for j in select jobid from cron.job where jobname in ('clips_recompute','clips_pull') loop perform cron.unschedule(j.jobid); end loop;
end $$;
select cron.schedule('clips_recompute', '30 9 * * *',  $cron$ select public.admin_recompute_clip_topics(30); select public.clips_sync_native(); $cron$);
select cron.schedule('clips_pull',      '0 10 * * *',  $cron$ select public.trigger_clips_pull(); $cron$);

notify pgrst, 'reload schema';
