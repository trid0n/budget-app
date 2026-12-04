-- month_closes: RLS enabled with no owner policy denies everything, its owner included.
-- The symptom is a close that will not record: "new row violates row-level security policy
-- for table month_closes" (42501) while the app otherwise works, because an unpolicied
-- select returns no rows rather than an error.
--
-- Run block 1 first and read it. If month_closes has no row in the result while months,
-- tx_assignments and the rest each have a *_owner row, run block 2.
-- Run the blocks SEPARATELY - the SQL Editor runs one script as a single transaction, and
-- it runs only the highlighted text when anything is selected.

-- ===== block 1: check =====
select tablename, policyname, cmd, qual, with_check
from pg_policies
where schemaname = 'public'
order by tablename, policyname;

-- ===== block 2: repair =====
alter table public.month_closes enable row level security;
drop policy if exists month_closes_owner on public.month_closes;
create policy month_closes_owner on public.month_closes
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- ===== block 3: verify =====
select policyname, cmd, qual, with_check
from pg_policies
where schemaname = 'public' and tablename = 'month_closes';
