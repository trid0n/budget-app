-- Adds the record_archives table used when a Records card is removed (archived) from the app.
-- Run the blocks SEPARATELY in the Supabase SQL Editor - it runs one script as a single
-- transaction, so one failing statement silently rolls back the rest, and it runs only the
-- highlighted text when anything is selected.

-- ===== block 1: table =====
create table if not exists public.record_archives (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  kind        text not null,
  archived_at timestamptz not null default now(),
  data        jsonb not null default '{}'::jsonb
);
create index if not exists record_archives_user on public.record_archives(user_id);

-- ===== block 2: owner policy (without this, RLS refuses every write, the owner's included) =====
alter table public.record_archives enable row level security;
drop policy if exists record_archives_owner on public.record_archives;
create policy record_archives_owner on public.record_archives
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
notify pgrst, 'reload schema';

-- ===== block 3: verify - expect one row, record_archives_owner, cmd ALL =====
select policyname, cmd, qual, with_check
from pg_policies
where schemaname = 'public' and tablename = 'record_archives';
