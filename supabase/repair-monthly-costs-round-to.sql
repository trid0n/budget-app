-- Run this in the Supabase SQL Editor.
--
-- Reported as "monthly costs are not saving when I update totals". monthly_costs had no
-- round_to column, which schema.sql has declared since 2026-07-27 but which was never
-- applied to the live database. Because saveMonthlyCosts is delete-then-insert, the DELETE
-- succeeded and the INSERT was then rejected with PGRST204 - so every edit emptied the table
-- rather than just losing the rounding field, and the next load fell back to the default
-- single "Public Transport" row.
--
-- Verified missing from this machine with an anonymous PostgREST select:
--   monthly_costs?select=round_to  ->  400 42703 "column monthly_costs.round_to does not exist"
-- while id / name / cost / sort_order all answered 200 [].
--
-- IF NOT EXISTS means this is safe to run whether or not the column is already there, and
-- safe to run twice.

alter table public.monthly_costs add column if not exists round_to numeric not null default 0;

notify pgrst, 'reload schema';

-- Verification: should list id, name, cost, round_to, sort_order (plus user_id).
select column_name, data_type
from information_schema.columns
where table_schema = 'public' and table_name = 'monthly_costs'
order by ordinal_position;
