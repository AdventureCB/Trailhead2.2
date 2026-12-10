-- Photo contests: maxPerUser = 0 (or missing) means UNLIMITED entries per
-- member. Kyle 2026-12-10: users should be able to submit multiple entries.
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
  v_max := coalesce((v_sec->>'maxPerUser')::int, 0);   -- 0 = unlimited
  if v_max > 0 then
    select count(*) into v_mine from public.forum_submissions where thread_id = p_thread_id and submission_key = p_key and user_id = v_uid and status <> 'rejected';
    if v_mine >= v_max then raise exception 'you have reached the limit of % entr%', v_max, case when v_max = 1 then 'y' else 'ies' end; end if;
  end if;
  -- hard safety cap so one account can't flood a contest
  select count(*) into v_mine from public.forum_submissions where thread_id = p_thread_id and submission_key = p_key and user_id = v_uid;
  if v_mine >= 50 then raise exception 'entry limit reached'; end if;
  insert into public.forum_submissions (thread_id, submission_key, user_id, image_url, caption)
  values (p_thread_id, p_key, v_uid, p_image_url, left(nullif(trim(coalesce(p_caption, '')), ''), 200))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end; $$;
notify pgrst, 'reload schema';
