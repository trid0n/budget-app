-- Household budget app: Supabase schema (Phase 1 — persistence + auth)
--
-- Run this once in the Supabase SQL Editor (Dashboard > SQL Editor > New query)
-- against a fresh project. Safe to re-run (uses IF NOT EXISTS / OR REPLACE
-- throughout) but not idempotent for data — this only creates structure.
--
-- Every table is scoped to auth.uid() via RLS. There is no service-role
-- bypass built into the app itself — the browser client only ever uses the
-- public anon key, so RLS is the only thing standing between users' rows.

-- ===================== helper: auto-bump updated_at =====================
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

-- ===================== singleton-per-user tables =====================
-- (one row per user_id — mirrors settings/ballet/etc being a single JS object today)

create table if not exists public.user_settings (
  user_id        uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  current_month  text,
  theme          text not null default 'light',
  last_goal      numeric not null default 0,
  balance_mode   text not null default 'live',
  manual_balance numeric not null default 0,
  period_mode    text not null default 'calendar',  -- 'calendar' or 'paycycle' — see index.html's recomputeEffectivePeriod()
  up_token       text,  -- Phase 1 only: client still calls Up Bank directly. Moves to an Edge Function secret in a later phase.
  last_up_balance numeric,  -- most recent successfully-fetched Up Bank balance, remembered across sessions/devices for when a live fetch isn't available
  is_admin       boolean not null default false,  -- app-level admin (Users tab, feature grants) — see admin_* functions below
  display_name   text,  -- optional, shown alongside email in the admin Users tab
  feature_tech         boolean not null default true,  -- Tech Replacement calculator — optional per user, default on
  feature_grocery       boolean not null default true,  -- Groceries calculator — optional per user, default on
  feature_monthlycosts boolean not null default true,  -- Monthly Costs calculator — optional per user, default on
  feature_ballet        boolean not null default false, -- LEGACY, unused since Recurring costs replaced the single Ballet calculator. Kept so old rows/RPC signatures stay valid; nothing reads it.
  feature_recurring     boolean not null default true,  -- Recurring costs card (Other Records) — ordinary self-service feature, no admin grant
  feature_up           boolean not null default true,  -- Up Bank tab — self-toggled from Account settings, AND admin-toggleable from the Users tab, default on
  feature_dashboard    boolean not null default true,  -- Dashboard tab — admin-toggleable per user from the Users tab, default on
  feature_records      boolean not null default true,  -- Other Records tab — admin-toggleable per user from the Users tab, default on
  feature_template     boolean not null default true,  -- Template tab — admin-toggleable per user from the Users tab, default on
  platform_hidden      jsonb not null default '{}'::jsonb,  -- self-service, NOT admin-controlled — {featureKey: ['mobile'|'pc', ...]} — which platforms each user has personally hidden a feature/tab on, layered on top of (not instead of) the feature_* grant above. See index.html's isFeatureVisibleNow().
  saver_order          jsonb not null default '[]'::jsonb,  -- Up Bank saver account ids in the order the user dragged their chips into on the Up tab. Anything absent sorts after these by balance (highest first), which is also the default for an empty array. See index.html's sortSaversForDisplay().
  tech_saver_account_id text,  -- Up saver the Tech replacements fund is kept in; its balance is compared with what the fund should hold. See index.html's renderTechFund().
  tech_monthly_amount  numeric,  -- the monthly transfer into the Tech saver as the user set it; null = follow the Tech table's suggested total. Drives the template's Tech replacements line. See index.html's updateTechTotal().
  annual_income        numeric,  -- gross-to-bank annual pay as the user knows it; null = work it out from observed pay transactions instead. The salary is authoritative where one or two observed pays are not (a part-period first pay, overtime, a bonus). See index.html's payScheduleForYear().
  pay_cadence_days     int,      -- how often pay arrives: 7, 14 or 28 days, or 30 meaning "same date each calendar month". null = 14. Chosen, not detected - detecting it needed two pays before the card could say anything, and the user would rather state it. See index.html's payScheduleForYear().
  goal_saver_account_id text,    -- Up saver the month-end close sends the month's goal amount to (the house fund). See index.html's sweepDestinations().
  excess_saver_account_id text,  -- Up saver the close sends whatever is left after the goal and the template transfers. See index.html's sweepDestinations().
  updated_at     timestamptz not null default now()
);

create table if not exists public.month_template (
  user_id      uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  income       jsonb not null default '[]'::jsonb,
  categories   jsonb not null default '[]'::jsonb,
  goal         numeric not null default 0,
  income_emoji text,  -- one emoji for the Income section header (like a category's own emoji) - see index.html's saveTemplateIncomeEmoji()
  updated_at   timestamptz not null default now()
);

create table if not exists public.ballet (
  user_id      uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  cost         numeric not null default 0,
  date_charged date,
  balance      numeric not null default 0,
  updated_at   timestamptz not null default now()
);

create table if not exists public.up_income_source (
  user_id     uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  key         text,
  label       text,
  updated_at  timestamptz not null default now()
);

create table if not exists public.grocery_settings (
  user_id  uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  days     int not null default 30,
  eat_out  numeric not null default 0
);

-- ===================== months: one row per user per YYYY-MM =====================
-- income/categories kept as JSONB — they're always loaded/saved as one cohesive
-- form for a single month, never queried piecemeal.

create table if not exists public.months (
  user_id      uuid references auth.users(id) on delete cascade default auth.uid(),
  month_key    text not null,
  income       jsonb not null default '[]'::jsonb,
  categories   jsonb not null default '[]'::jsonb,
  notes        text not null default '',
  goal         numeric not null default 0,
  income_emoji text,  -- one emoji for the Income section header (like a category's own emoji) - see index.html's saveMonthIncomeEmoji()
  goal_transferred boolean not null default false,  -- the month's savings goal has already been moved out of spending by hand, so the close must not claim it again - see index.html's saveMonthGoalTransferred()
  updated_at   timestamptz not null default now(),
  primary key (user_id, month_key)
);

-- ===================== keyed-note map (currently unused by the app, kept per request) =====================

create table if not exists public.price_change_notes (
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  key         text not null,
  note        text not null default '',
  updated_at  timestamptz not null default now(),
  primary key (user_id, key)
);

-- ===================== independent row lists =====================
-- Each of these is add/remove-one-row-at-a-time in the UI, with manual
-- drag-to-reorder, so each carries an explicit sort_order (Postgres does not
-- preserve insert order). ids are plain text and client-generated (the app's
-- existing uid() helper), not uuid defaults — the client never has to read a
-- generated id back after insert.

create table if not exists public.tech_items (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  name        text not null default '',
  cost        numeric not null default 0,
  lifespan    numeric,
  last_purchased date,  -- drives the "next purchase" progress bar (lifespan measured from here)
  sort_order  int not null default 0
);
alter table public.tech_items add column if not exists last_purchased date;

create table if not exists public.grocery_items (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  name        text not null default '',
  cost        numeric not null default 0,
  sort_order  int not null default 0
);

create table if not exists public.grocery_item_breakdown (
  id               text primary key,
  grocery_item_id  text not null references public.grocery_items(id) on delete cascade,
  user_id          uuid references auth.users(id) on delete cascade default auth.uid(),
  name             text not null default '',
  cost             numeric not null default 0,
  sort_order       int not null default 0
);
create index if not exists grocery_item_breakdown_parent_idx on public.grocery_item_breakdown(grocery_item_id);

create table if not exists public.mtg_rows (
  id                text primary key,
  user_id           uuid references auth.users(id) on delete cascade default auth.uid(),
  item              text not null default '',
  date_bought       text,  -- free text, not a real date — source data is notes like "April 3-11*, some bought on 3rd..."
  cost              numeric not null default 0,
  expected_revenue  numeric not null default 0,  -- an estimate only; profit is NOT based on this
  actual_revenue    numeric,  -- nullable on purpose: null means "not sold yet" (left out of revenue entirely), which is a different thing from a real 0. Profit and the totals run off this — see index.html's updateMtgTotals()
  sort_order        int not null default 0
);

create table if not exists public.monthly_costs (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  name        text not null default '',
  cost        numeric not null default 0,
  round_to    numeric not null default 0,  -- 0 = no rounding; otherwise round the monthly cost to the nearest multiple of this
  sort_order  int not null default 0
);

-- Costs charged on a repeating cycle that isn't monthly (every N weeks). Replaces the
-- old single-row public.ballet table, which only ever held one such cost on a hardcoded
-- 6-week cycle. Each row syncs to the template item sharing its name, the same way
-- monthly_costs rows do — see index.html's syncRecurringToTemplate().
create table if not exists public.recurring_costs (
  id           text primary key,
  user_id      uuid references auth.users(id) on delete cascade default auth.uid(),
  name         text not null default '',
  cost         numeric not null default 0,   -- charged each cycle
  every_weeks  int not null default 6,       -- cycle length in weeks
  date_charged date,                         -- last time it was charged; drives the next-charge date and the catch-up maths
  balance      numeric not null default 0,   -- saved so far; kept in step with the linked saver's real balance when saver_account_id is set, otherwise typed in by hand
  saver_account_id text,                     -- optional Up saver account id this row's balance tracks. An explicit link rather than matching on name, which broke whenever either side was renamed
  sort_order   int not null default 0
);

-- ===================== transaction assignment / rule tables =====================

create table if not exists public.tx_assignments (
  tx_id       text not null,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  cat_id      text,
  item_id     text,
  month_key   text,
  description text,
  item_name   text,
  tx_date     timestamptz,
  tx_amount   numeric,
  excluded    boolean not null default false,
  primary key (user_id, tx_id)
);

create table if not exists public.tx_rules (
  merchant_key         text not null,
  user_id              uuid references auth.users(id) on delete cascade default auth.uid(),
  category_name        text,
  item_name            text,
  threshold            numeric,
  above_category_name  text,
  above_item_name      text,
  primary key (user_id, merchant_key)
);

-- Keyed by the Up account ID a savings transfer moves money INTO, not a description -
-- unlike tx_rules, transfer descriptions are generic/identical across every saver, so the
-- destination account is the only thing that reliably tells them apart. See index.html's
-- autoApplyTxRules()/maybeShowTransferRememberPopup().
create table if not exists public.up_transfer_rules (
  transfer_account_id  text not null,
  user_id              uuid references auth.users(id) on delete cascade default auth.uid(),
  account_name         text,
  category_name        text,
  item_name            text,
  primary key (user_id, transfer_account_id)
);

-- ===================== month closes =====================
-- Append-only: one row per close of a month, never updated. The whole point is that the
-- figure you swept on cannot be rewritten by a later edit to that month, so a re-close
-- inserts a second row rather than changing the first - the history IS the audit trail.
-- id is generated client-side (text, like recurring_costs) so this needs no pgcrypto.
create table if not exists public.month_closes (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  month_key   text not null,
  closed_at   timestamptz not null default now(),
  amount      numeric not null default 0,   -- the figure swept out of spending
  breakdown   jsonb not null default '{}'::jsonb,  -- every term of that figure, incl. the balance and where it came from
  totals      jsonb not null default '{}'::jsonb,  -- income/cost/charged/goal at close, so a later edit to the month is detectable
  snapshot    jsonb not null default '{}'::jsonb,  -- every line's amount + crossed state at close
  warnings    jsonb not null default '[]'::jsonb,  -- the checks that were failing WHEN it was closed, so "why did I send that?" stays answerable
  splits      jsonb not null default '[]'::jsonb,  -- [{saverId, saverName, amount}] - the plan recorded, not an executed transfer
  note        text not null default ''
);
create index if not exists month_closes_user_month on public.month_closes(user_id, month_key);

-- ===================== record archives =====================
-- A Records card's data, snapshotted when the card is removed so the card can come back blank.
-- kind is the card ('tech','grocery','recurring','mtg','monthlycosts'); data is that card's
-- whole in-app state as it was. Restoring puts it back in the live table and deletes the row.
create table if not exists public.record_archives (
  id          text primary key,
  user_id     uuid references auth.users(id) on delete cascade default auth.uid(),
  kind        text not null,
  archived_at timestamptz not null default now(),
  data        jsonb not null default '{}'::jsonb
);
create index if not exists record_archives_user on public.record_archives(user_id);

-- ===================== updated_at triggers =====================

drop trigger if exists set_updated_at on public.user_settings;
create trigger set_updated_at before update on public.user_settings
  for each row execute function public.set_updated_at();

drop trigger if exists set_updated_at on public.month_template;
create trigger set_updated_at before update on public.month_template
  for each row execute function public.set_updated_at();

drop trigger if exists set_updated_at on public.ballet;
create trigger set_updated_at before update on public.ballet
  for each row execute function public.set_updated_at();

drop trigger if exists set_updated_at on public.up_income_source;
create trigger set_updated_at before update on public.up_income_source
  for each row execute function public.set_updated_at();

drop trigger if exists set_updated_at on public.months;
create trigger set_updated_at before update on public.months
  for each row execute function public.set_updated_at();

drop trigger if exists set_updated_at on public.price_change_notes;
create trigger set_updated_at before update on public.price_change_notes
  for each row execute function public.set_updated_at();

-- ===================== row level security =====================
-- One "owner" policy per table: a row is only visible/writable by the user
-- it belongs to. auth.uid() = user_id covers select/insert/update/delete.

do $$
declare
  t text;
begin
  foreach t in array array[
    'user_settings','month_template','ballet','up_income_source','grocery_settings',
    'months','price_change_notes','tech_items','grocery_items','grocery_item_breakdown',
    'mtg_rows','monthly_costs','tx_assignments','tx_rules','up_transfer_rules','recurring_costs',
    'month_closes','record_archives'
  ]
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I_owner on public.%I', t, t);
    execute format(
      'create policy %I_owner on public.%I for all using (auth.uid() = user_id) with check (auth.uid() = user_id)',
      t, t
    );
  end loop;
end $$;

-- ===================== admin support functions =====================
-- The blanket owner-only RLS above deliberately has no admin exception — user_settings
-- also holds up_token (a plaintext Up Bank API token), so a blanket "admins can read
-- every row" policy would let an admin read other users' bank tokens. Instead, these
-- security definer functions bypass RLS internally but (a) re-check the caller is an
-- admin before doing anything, (b) only ever return/write a hardcoded column allowlist
-- that never includes up_token, and (c) for writes, match the target column against a
-- hardcoded list rather than interpolating client input into SQL.

-- Postgres won't let CREATE OR REPLACE change a function's return row shape (only the
-- body) - needed once here since feature_up/dashboard/records/template were added to
-- this function's RETURNS TABLE after it already existed in earlier installs.
drop function if exists public.admin_list_users();
create or replace function public.admin_list_users()
returns table(
  user_id uuid, email text, display_name text, is_admin boolean,
  feature_tech boolean, feature_grocery boolean, feature_monthlycosts boolean, feature_ballet boolean,
  feature_up boolean, feature_dashboard boolean, feature_records boolean, feature_template boolean
)
language plpgsql security definer set search_path = public as $$
begin
  -- Table aliased and columns qualified below because RETURNS TABLE(user_id, ..., is_admin, ...)
  -- above implicitly declares PL/pgSQL variables of those same names, which would otherwise be
  -- ambiguous against user_settings' own user_id/is_admin columns in this unqualified check.
  if not exists (select 1 from public.user_settings us where us.user_id = auth.uid() and us.is_admin) then
    raise exception 'not authorized';
  end if;
  return query
    -- auth.users.email is varchar(255), not text - cast explicitly or Postgres rejects
    -- this with "structure of query does not match function result type".
    select u.id, u.email::text, s.display_name, coalesce(s.is_admin,false), coalesce(s.feature_tech,true),
           coalesce(s.feature_grocery,true), coalesce(s.feature_monthlycosts,true), coalesce(s.feature_ballet,false),
           coalesce(s.feature_up,true), coalesce(s.feature_dashboard,true), coalesce(s.feature_records,true), coalesce(s.feature_template,true)
    from auth.users u left join public.user_settings s on s.user_id = u.id
    order by u.created_at asc;
end; $$;

create or replace function public.admin_set_feature(target_user_id uuid, feature_name text, enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.user_settings where user_id = auth.uid() and is_admin) then
    raise exception 'not authorized';
  end if;
  if feature_name not in ('feature_tech','feature_grocery','feature_monthlycosts','feature_ballet','feature_recurring','feature_up','feature_dashboard','feature_records','feature_template') then
    raise exception 'unknown feature';
  end if;
  insert into public.user_settings(user_id) values (target_user_id) on conflict (user_id) do nothing;
  if feature_name = 'feature_tech' then update public.user_settings set feature_tech = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_grocery' then update public.user_settings set feature_grocery = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_monthlycosts' then update public.user_settings set feature_monthlycosts = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_ballet' then update public.user_settings set feature_ballet = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_recurring' then update public.user_settings set feature_recurring = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_up' then update public.user_settings set feature_up = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_dashboard' then update public.user_settings set feature_dashboard = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_records' then update public.user_settings set feature_records = enabled where user_id = target_user_id;
  elsif feature_name = 'feature_template' then update public.user_settings set feature_template = enabled where user_id = target_user_id;
  end if;
end; $$;

create or replace function public.admin_set_is_admin(target_user_id uuid, enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.user_settings where user_id = auth.uid() and is_admin) then
    raise exception 'not authorized';
  end if;
  if target_user_id = auth.uid() and not enabled then
    raise exception 'cannot demote your own account';
  end if;
  insert into public.user_settings(user_id) values (target_user_id) on conflict (user_id) do nothing;
  update public.user_settings set is_admin = enabled where user_id = target_user_id;
end; $$;

revoke all on function public.admin_list_users() from public;
revoke all on function public.admin_set_feature(uuid, text, boolean) from public;
revoke all on function public.admin_set_is_admin(uuid, boolean) from public;
grant execute on function public.admin_list_users() to authenticated;
grant execute on function public.admin_set_feature(uuid, text, boolean) to authenticated;
grant execute on function public.admin_set_is_admin(uuid, boolean) to authenticated;
