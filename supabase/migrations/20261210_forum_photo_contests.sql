-- ============================================================================
-- FORUM — photo contests: submit → admin review → vote poll
-- ============================================================================
-- A `{type:'submission', submissionKey, prompt, maxPerUser, closesAt}` section
-- in a thread lets members upload a photo (+ caption). Admin approves /
-- rejects in the thread, then taps CREATE VOTE POLL → the approved entries
-- become image options of a regular `{type:'poll'}` section appended to the
-- same thread (votes use forum_poll_votes as usual). Idempotent.
-- ============================================================================

create table if not exists public.forum_submissions (
  id             uuid primary key default gen_random_uuid(),
  thread_id      uuid not null references public.forum_threads(id) on delete cascade,
  submission_key text not null,                 -- matches the section's submissionKey
  user_id        uuid not null references auth.users(id) on delete cascade,
  image_url      text not null,
  caption        text,
  status         text not null default 'pending' check (status in ('pending','approved','rejected')),
  reviewed_by    uuid references auth.users(id) on delete set null,
  reviewed_at    timestamptz,
  created_at     timestamptz not null default now()
);
create index if not exists forum_submissions_thread_idx on public.forum_submissions (thread_id, submission_key, created_at desc);
alter table public.forum_submissions enable row level security;
-- Everyone sees approved entries; owners see their own; admins see all.
drop policy if exists forum_submissions_select on public.forum_submissions;
create policy forum_submissions_select on public.forum_submissions
  for select using (status = 'approved' or auth.uid() = user_id or public.is_admin(auth.uid()));
drop policy if exists forum_submissions_admin_update on public.forum_submissions;
create policy forum_submissions_admin_update on public.forum_submissions
  for update using (public.is_admin(auth.uid())) with check (public.is_admin(auth.uid()));
drop policy if exists forum_submissions_own_delete on public.forum_submissions;
create policy forum_submissions_own_delete on public.forum_submissions
  for delete using (auth.uid() = user_id and status = 'pending' or public.is_admin(auth.uid()));
-- INSERT only through the RPC (validates the section).
alter table public.forum_submissions replica identity full;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='forum_submissions') then
    alter publication supabase_realtime add table public.forum_submissions;
  end if;
end $$;

-- Find a section by type + key inside a thread's sections jsonb.
create or replace function public._forum_section(p_thread_id uuid, p_type text, p_key_field text, p_key text)
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select s from public.forum_threads t, jsonb_array_elements(coalesce(t.sections, '[]'::jsonb)) s
  where t.id = p_thread_id and t.hidden_at is null and s->>'type' = p_type and s->>p_key_field = p_key
  limit 1;
$$;

create or replace function public.forum_submission_create(p_thread_id uuid, p_key text, p_image_url text, p_caption text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_uid uuid := auth.uid(); v_sec jsonb; v_max int; v_mine int; v_id uuid;
begin
  if v_uid is null then raise exception 'sign in to enter'; end if;
  if p_image_url is null or p_image_url !~ '^https://' then raise exception 'image required'; end if;
  v_sec := public._forum_section(p_thread_id, 'submission', 'submissionKey', p_key);
  if v_sec is null then raise exception 'contest not found'; end if;
  if v_sec->>'closesAt' is not null and (v_sec->>'closesAt')::timestamptz <= now() then raise exception 'entries are closed'; end if;
  v_max := greatest(1, coalesce((v_sec->>'maxPerUser')::int, 1));
  select count(*) into v_mine from public.forum_submissions where thread_id = p_thread_id and submission_key = p_key and user_id = v_uid and status <> 'rejected';
  if v_mine >= v_max then raise exception 'you have already entered % time%', v_max, case when v_max = 1 then '' else 's' end; end if;
  insert into public.forum_submissions (thread_id, submission_key, user_id, image_url, caption)
  values (p_thread_id, p_key, v_uid, p_image_url, left(nullif(trim(coalesce(p_caption, '')), ''), 200))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end; $$;
grant execute on function public.forum_submission_create(uuid, text, text, text) to authenticated;

create or replace function public.admin_forum_submission_set_status(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_admin(auth.uid()) then raise exception 'admin only'; end if;
  if p_status not in ('pending','approved','rejected') then raise exception 'bad status'; end if;
  update public.forum_submissions set status = p_status, reviewed_by = auth.uid(), reviewed_at = now() where id = p_id;
end; $$;
grant execute on function public.admin_forum_submission_set_status(uuid, text) to authenticated;

-- Approved entries → a new image poll section appended to the thread.
-- Returns the updated sections so the client can refresh the open thread.
create or replace function public.admin_forum_submissions_to_poll(p_thread_id uuid, p_key text, p_question text, p_close_hours int default 168, p_multi boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_opts jsonb := '[]'::jsonb; r record; v_poll_id text; v_sections jsonb; v_poll jsonb; v_n int := 0;
begin
  if not public.is_admin(auth.uid()) then raise exception 'admin only'; end if;
  for r in
    select s.id, s.image_url, s.caption, coalesce(p.handle, '') handle, coalesce(p.full_name, p.handle, 'Member') name
    from public.forum_submissions s left join public.profiles p on p.id = s.user_id
    where s.thread_id = p_thread_id and s.submission_key = p_key and s.status = 'approved'
    order by s.created_at asc
  loop
    v_n := v_n + 1;
    v_opts := v_opts || jsonb_build_array(jsonb_build_object(
      'id', 'o_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8),
      'label', coalesce(nullif(r.caption, ''), r.name),
      'imageUrl', r.image_url, 'handle', r.handle, 'submissionId', r.id));
    exit when v_n >= 30;
  end loop;
  if v_n < 2 then raise exception 'approve at least two entries first'; end if;
  v_poll_id := 'poll_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8);
  v_poll := jsonb_build_object('type', 'poll', 'pollId', v_poll_id,
    'question', left(coalesce(nullif(trim(p_question), ''), 'Vote for your favorite'), 200),
    'options', v_opts, 'multi', coalesce(p_multi, false), 'allowCustom', false,
    'closesAt', case when coalesce(p_close_hours, 0) > 0 then (now() + (p_close_hours || ' hours')::interval) else null end,
    'fromSubmissionKey', p_key);
  update public.forum_threads
     set sections = coalesce(sections, '[]'::jsonb) || jsonb_build_array(v_poll), updated_at = now()
   where id = p_thread_id
   returning sections into v_sections;
  return jsonb_build_object('ok', true, 'pollId', v_poll_id, 'sections', v_sections);
end; $$;
grant execute on function public.admin_forum_submissions_to_poll(uuid, text, text, int, boolean) to authenticated;

-- Make forum_poll_add_option tolerate image polls (no-op: options with
-- imageUrl just have an extra key; containment check in vote RLS is unaffected).
notify pgrst, 'reload schema';
