-- ============================================================================
-- FORUM — persisted reply_count on threads
-- ============================================================================
-- Thread cards showed "0 replies" until the thread was opened: replies are
-- lazy-loaded per thread, and the card counted the loaded array. Keep a
-- denormalized count on the thread row (trigger-maintained, hidden replies
-- excluded) so lists are right on first paint; the realtime UPDATE on
-- forum_threads also keeps every open list live. Idempotent.
-- ============================================================================

alter table public.forum_threads add column if not exists reply_count int not null default 0;

create or replace function public._recount_forum_thread(p_thread_id uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  update public.forum_threads t
     set reply_count = (select count(*) from public.forum_replies r where r.thread_id = p_thread_id and r.hidden_at is null)
   where t.id = p_thread_id;
$$;

create or replace function public.forum_replies_recount() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'DELETE' then perform public._recount_forum_thread(old.thread_id); return old; end if;
  perform public._recount_forum_thread(new.thread_id);
  if tg_op = 'UPDATE' and old.thread_id is distinct from new.thread_id then perform public._recount_forum_thread(old.thread_id); end if;
  return new;
end; $$;
drop trigger if exists forum_replies_recount on public.forum_replies;
create trigger forum_replies_recount
  after insert or delete or update of hidden_at, thread_id on public.forum_replies
  for each row execute function public.forum_replies_recount();

-- Backfill.
update public.forum_threads t
   set reply_count = coalesce((select count(*) from public.forum_replies r where r.thread_id = t.id and r.hidden_at is null), 0);

notify pgrst, 'reload schema';
