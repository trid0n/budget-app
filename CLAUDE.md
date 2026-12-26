# Budget app — project notes for Claude

Read this before doing anything else in this repo. It captures state and decisions from a
very long prior session that won't be in a fresh context window. `README.md` has the
one-time setup steps (Supabase project, Vercel, keep-alive) — this file is about the
app's current shape, decisions made, and what's still open.

## What this is

A single-file household budgeting web app for one household (Liam + partner), used daily.
`index.html` (~5,750 lines, ~345KB) is the entire app — vanilla JS/CSS/HTML, no build
step, no framework. It's deployed as a static site on Vercel, data lives in Supabase
(Postgres + Auth), and it optionally connects to the Up Bank API (Australian bank) client-side
to pull real transactions and auto-assign them to budget line items.

Repo: `github.com/trid0n/budget-app`, deployed via Vercel from `main` (auto-deploy on push).

## Architecture essentials

- **Everything is in `index.html`.** CSS in a `<style>` block, all JS in `<script>` tags
  near the end of `<body>`. `migrate.html` was a one-time IndexedDB→Supabase migration
  tool (job's done, kept for history but not part of the live app). `legacy/` holds the
  pre-migration app version, also just history.
- **Supabase**: schema in `supabase/schema.sql`. `SUPABASE_URL` and `SUPABASE_ANON_KEY`
  are hardcoded as JS constants directly in `index.html` (not env vars) — this is
  intentional, not a leak. Row Level Security is the actual security boundary (every
  table policy is `user_id = auth.uid()`), so the anon key being public is expected
  Supabase usage, same as a Stripe *publishable* key.
- **Auth**: Supabase email/password, self-service sign-up is open on the public URL.
  Anyone can create an account, but RLS means they only ever see their own (empty) data.
- **Up Bank integration**: the personal access token is stored client-side
  (`user_settings.up_token`) and used to call `api.up.com.au` directly from the browser.
  This was a deliberate Phase-1 scope decision (see README's "What's deliberately not
  done yet") — moving it behind a Supabase Edge Function is a known future improvement,
  not yet started.
- **Single-file, not split into modules.** Also a deliberate deferred decision, not an
  oversight.
- **`db` object** (~line 1250) is the entire persistence layer — one method per
  load/save operation, each a thin wrapper over `sb.from(table)...`. If you're adding a
  new persisted field, this is where to wire it up, alongside a matching column in
  `supabase/schema.sql`.

## Schema migrations — NOT all applied (corrected 2026-08-24)

**This section used to claim every migration was confirmed run. That was wrong**, and it cost a
long debugging session. `user_settings` had no `period_mode` column, proven by a live
`PGRST204: Could not find the 'period_mode' column of 'user_settings' in the schema cache`.
Because every setting is written as ONE row, that single missing column made the **entire**
settings save fail — `current_month`, `theme`, `last_goal` and `balance_mode` all silently
stopped persisting too, and nothing surfaced because `saveSettings()` swallows errors.
`supabase/repair-user-settings-columns.sql` adds every column `schema.sql` declares, using
`add column if not exists` so it's safe to run repeatedly, plus a `notify pgrst, 'reload schema'`
and a verification query. `db.saveSettings` now also drops a column PostgREST reports as unknown
and retries, so one absent column can never again take the rest of the row down with it.
**Do not trust a "migration confirmed run" note again without checking.** The cheap check is to
attempt a write and read the error, exactly as above.

**Better: check it from this machine, with no psql, no CLI and no login.** Hit PostgREST with the
public anon key out of `index.html` and compare against a table known to exist. RLS means an
unauthenticated select returns no rows, so an existing table answers `HTTP 200 []` while a missing
one answers `HTTP 404 PGRST205 "Could not find the table … in the schema cache"`; a missing column
answers `400 42703`. Loop the table or column names and the odd one out is obvious. To check RLS
itself, POST `{}` anonymously: the owner policy answers `401 42501 "new row violates row-level
security policy"` and nothing is written either way, whereas a null-key or not-null error back
instead means RLS is NOT on and anyone can write. Compare against a table whose policy is known
good, so the result is read against a control rather than an assumption. This sends no personal
data and reads none. It caught a migration the user had reported running (see below) that had in
fact rolled back.

Two Supabase SQL Editor traps that make a migration look run when it wasn't, both seen here: the
whole script executes as ONE transaction, so a single failing statement silently rolls back the
`create table` with it; and it runs only the HIGHLIGHTED text when anything is selected. Hand over
long migrations split into separate runnable blocks so one failure can't undo the rest.

The list below is what schema.sql declares and what *was* believed applied as of 2026-08-15:
`period_mode`, `platform_hidden`, `saver_order` and `feature_recurring` on `user_settings`;
the `up_transfer_rules` table; `actual_revenue` on `mtg_rows`; and the `recurring_costs`
table (plus its RLS policy). `supabase/schema.sql` is the source of truth and matches the
live database.

**Schema changes still cannot be applied by Claude** — there is no `psql`/`supabase` CLI
here, only the Supabase SQL Editor, which a human has to run. So if you add a column or
table: update `schema.sql`, write the code to fail soft without it (every `db.*` call is
already wrapped so a rejected column is swallowed rather than breaking the page), and give
the user the exact SQL. Say plainly which behaviour is dead until they run it — a save that
silently no-ops is the usual symptom, and `db.saveMtg`-style whole-row saves fail entirely
rather than losing one field.

`saver_account_id` on `recurring_costs` (linking a recurring cost's "saved so far" to a
specific Up saver) is included in that — confirmed run 2026-08-15.

Two tables are deliberately left in place but unused: `public.ballet` and the
`feature_ballet` column, orphaned when Recurring costs replaced the single Ballet
calculator. Safe to drop once no old client is running.

## How to test changes (established pattern — use this, don't skip verification)

This machine has **no `node`, `npm`, `gh`, or `supabase` CLI**. There's no way to syntax-check
JS outside a browser. The established, repeatedly-used workflow for any non-trivial change:

1. `cp index.html index-test.html`
2. Write `scratch-server.ps1` — a tiny PowerShell `System.Net.HttpListener` static file
   server on port 8973, serving `index-test.html` at `/`.
3. Write `.claude/launch.json` pointing at it (see any recent commit for the exact
   contents, or ask — it's a fixed template reused every time).
4. In `index-test.html`, insert a stub block right before `(async function init(){` that:
   - Overrides `sb.auth.getSession`/`onAuthStateChange` to fake a logged-in session
     (no real Supabase auth needed).
   - Overrides every `db.load*`/`db.save*` method to read/write an in-memory `_fakeDb`
     object instead of hitting real Supabase.
   - Optionally overrides `window.upFetch` to return canned fake Up Bank transaction data
     shaped like the real API (`{data:[{id, attributes:{description, amount:{value,
     currencyCode}, createdAt, status}, relationships:{}}], links:{}}`).
5. `mcp__Claude_Browser__preview_start` with the launch config, then use
   `read_console_messages(onlyErrors:true)`, `javascript_tool` (`javascript_exec`), and
   `computer` screenshots to actually exercise the feature and confirm it works —
   not just that it loads.
6. **Always clean up before committing**: `rm -f index-test.html scratch-server.ps1
   .claude/launch.json; rmdir .claude` (if `.claude` was created fresh — don't remove it
   if `.claude/settings.local.json` already existed there).

This caught multiple real bugs this session that static reading alone missed (see
"Bugs found this way" below). Don't skip it for anything touching app logic.

**Gotcha**: `javascript_exec` calls are separate tool round-trips with real wall-clock
gaps between them (often several seconds). Any UI with a `setTimeout` auto-dismiss (like
the transaction-remember popup, ~9s) can expire *between* your tool calls even though your
test script looks synchronous. Combine multi-step interactions into a single
`javascript_exec` call when timing matters.

## Workflow expectations (established this session, don't relitigate)

- **Commit and push directly to `main` without asking permission**, once a change is
  verified working. This was established early and repeated throughout — don't ask "should
  I commit?" for routine fixes/features.
- Exception: if a commit is blocked by the platform's own secret-detection safety
  classifier (happened once, for a Supabase anon key — a false positive since that key is
  meant to be public), don't fight it. Explain to the user and give them the exact
  `git commit`/`git push` commands to run themselves.
- Minimal, verified-necessary changes over defensive/speculative ones. Example: a
  strikethrough-toggle bug fix originally included an extra defensive exclusion clause
  that wasn't actually needed — it was reverted before committing because it was unproven
  scope creep. Default to the smallest fix that's confirmed to work.
- Don't add comments explaining *what* code does; only *why*, when non-obvious (a
  constraint, a workaround, an invariant). This codebase's existing comment style is a
  good model — keep matching it.
- When a request is genuinely open-ended ("suggest ways to…"), answer with a short set of
  concrete options and a recommendation — don't just build one interpretation.
  Architecturally significant ambiguity (e.g. "should this redesign keep or drop existing
  behavior X?") is worth one clarifying question before building, not a guess.

## Recent feature history (chronological, newest last)

Roughly the last ~25 commits, grouped by theme (see `git log` for exact messages):

1. **Strikethrough rendering** on charged items — went through several iterations to get
   pixel-accurate positioning (canvas text measurement + real DOM layout, not guessed
   metrics), landed on an empirically-calibrated result.
2. **Performance**: sequential → parallel → batched Supabase reads for month-switching,
   dashboard, and insights (was causing multi-second delays). `db.loadMonths(keys)`
   batches multiple month reads into one request.
3. **Category emoji system**: auto-matched from category name (whole-word regex, not
   substring, to avoid false positives like "car" matching "care"), manually
   overridable via a searchable ~290-entry picker, shown consistently across Ledger,
   Template, transaction lists, Dashboard.
4. **Transactions-list side panel**: replaced an old modal with a side-popping panel
   reusing the same floating-panel infrastructure as the Groceries/Tech inline source
   tables (`#inlinePanelHost`, `positionOneInlinePanel`/`renderOpenInlinePanels`). Fixed
   a real pre-existing bug in the process: `#inlinePanelHost` is a DOM *sibling* of
   `#view-ledger`, not a descendant (it's declared after all `.view` divs close), so click
   listeners on `#view-ledger` can never see clicks on its floating content — has to be a
   `document.body`-level listener. This bit us more than once; if you're adding
   interactive content to `#inlinePanelHost`, remember this.
5. **Runtime crash fix**: `findCatItemByName()` used to return a truthy `{cat, item}`
   object even when `item` wasn't found (both branches), so callers' `if(!found) return`
   never caught it — crashed with "Cannot read properties of undefined (reading
   'amount')" whenever a saved merchant rule pointed at an item that had since been
   renamed/deleted. Now returns `null` in that case. Worth remembering as a pattern to
   watch for elsewhere: a function that "found the container but not the thing inside it"
   should return falsy, not a partially-populated object.
6. **Keep-alive workflow fix**: `.github/workflows/keepalive.yml` had been failing on
   *every single run since #1* because `SUPABASE_URL`/`SUPABASE_ANON_KEY` were never
   actually added as GitHub repo secrets (a manual step from the original setup docs that
   silently never happened). Fixed by hardcoding the same public anon key/URL that's
   already in `index.html` directly into the workflow — removes a manual setup step
   that has no one around to redo if missed again. If you ever see this workflow failing,
   check `Actions → Supabase keep-alive` on GitHub for the actual error first.
7. **Pay-cycle budgeting toggle**: `settings.periodMode` (`'calendar'` | `'paycycle'`,
   see schema note above). In pay-cycle mode, "the current month" rolls over to next
   calendar month as soon as a transaction matching the linked Up Bank income source
   lands — not on the 1st. Live/manual bank balance is now only folded into the "left
   over after your goal" figure when viewing the actual current period (`isCurrentPeriod()`)
   — browsing a past/future month no longer has today's balance bleeding into its numbers.
8. **Merchant-rule redesign**: replaced a buried "remember this merchant" checkbox +
   two-item (above/below threshold) rule type with a small anchored popup (tick/cross/$
   icons) that appears after every manual transaction assignment. Rules are now
   single-item + optional minimum-amount gate (the two-item split was deliberately
   dropped — see commit `3c84778` for the reasoning). Added a "Manage merchant rules"
   list (Up Bank tab) to review/delete saved rules directly.
9. **Polish pass**: dark-mode flash on load fixed (theme cached in `localStorage`,
   applied synchronously before first paint, corrected once real settings load); Up Bank
   timeframe filters (1yr/all-time/custom/pay-cycle ones) tucked behind a "more options"
   gear toggle, leaving just Last month/3 months/6 months visible; login page visually
   redesigned (found and fixed a real bug in the process — the primary button's text was
   invisible, same color as its own background, due to a CSS specificity fight between
   `.mini-btn.gold` (2 classes) and `.auth-submit` (1 class); fixed via ID selector);
   Monthly Costs "no rounding" option removed from the *inline* table opened from a
   Budget-tab item (still available in the full Other Records table); income-source
   display replaced a run-on instructional sentence with a clean chip/pill.
10. **Sidebar highlight animation, long-press name preview, transaction-linked amount
    floor, income replace-vs-add, income emoji**: the sidebar's active-tab highlight now
    slides between tabs (`updateSideHighlight()`) instead of jumping; long-pressing an
    item/transaction name on mobile shows a floating tooltip with the full text instead
    of entering edit mode (`bindLongPressReveal(..., {preventEdit:true})`); an item's
    amount can no longer be manually set below its linked transactions' total (snaps
    back with a toast); a month's first real income transaction now *replaces* the
    template's estimated amount instead of adding to it (`applyTxAmountToItem()`) —
    later transactions the same month still add normally; income line items can now
    have their own emoji (the category emoji picker was generalized to a `kind`
    parameter — `'cat'|'tplCat'|'income'|'tplIncome'` — rather than duplicated).
11. **Up Bank saver-transfer auto-mapping**: recurring savings transfers (the user does a
    batch to various savers around the 1st of each month) can now be mapped once
    (destination account → template item) via the same remember-popup pattern as
    merchant rules, then auto-attributed every month after — see `transferRules`,
    `maybeShowTransferRememberPopup()`, and the `up_transfer_rules` migration above.
    Keyed on the transfer's destination account ID (`relationships.transferAccount.data.id`),
    not description text — confirmed with the user that Up's transfer descriptions are
    generic/identical across every saver, so text can't tell them apart the way merchant
    rules do for normal spending.

12. **Guessed-transaction exclude button**: guessed rows already had "?" (confirm) and "×"
    (wrong guess — opens search) but no direct way to exclude one outright; added a third
    "–" button wiring up the previously-dead `data-tx-exclude` click handler.
13. **Auto-exclude covered transactions**: a reimbursed expense (matching "Cover from X"
    transfer within 48h, same amount) now stays excluded even if it was already assigned
    to an item — `autoApplyTxRules()` reverses the prior contribution and re-excludes it,
    guarding against a real race where `refreshUpData()` can call this before `monthData`
    exists yet (waits rather than excluding-without-reversing in that case).
14. **Per-platform tab visibility**: each user can now hide a feature/tab they have access
    to on just their phone or just their PC (`platformHidden`, self-service, layered on
    top of — not instead of — the existing admin on/off grant) — see the `platform_hidden`
    migration above and `isFeatureVisibleNow()`/`refreshAllFeatureVisibility()`. Shipped
    first as two independent mobile/PC toggles, then reworked on request into one 4-way
    segmented control per feature (Both/Phone/PC/Off) — "hidden on both" is as valid a
    choice as either single-platform one, and one tap reaches any state.
15. **Per-item "restore to template"**: a `›` button next to each item row's delete opens a
    small shared floating menu (`#itemRowMenuPanel`, one instance repositioned per click)
    with `restoreItemToTemplate()`. For a source-synced item (Tech/Groceries/Ballet/Monthly
    Costs) it re-runs that source's own apportionment rather than copying the template's
    flat number — those two are never the same value for day-apportioned items like Public
    Transport. Deliberately not reusing `syncAmountEverywhere()`: that no-ops on a past
    month by design, but an explicit restore click should still work there.
16. **Items follow their transactions' total**: `applyTxAmountToItem()` now *sets* an item to
    the sum of all its linked transactions instead of adding onto whatever the amount
    happened to be (which blended a stale template estimate with real transactions). Self-
    corrects prior drift. A manually-typed amount still sticks until the next transaction
    is attributed to that item.
17. **Ctrl/Cmd-click multi-select in the Up tab**: builds a `selectedTxIds` selection; the
    next assign / confirm-guess / exclude applies to every selected transaction. Shared
    `assignTxToItem()` / `excludeTx()` / `applyBulkAssignIfSelected()` helpers were factored
    out of the four existing call sites so all of them get bulk-apply without duplication.
18. **New jar-and-coin logo + Template tab icon**: favicon and sidebar brand mark redrawn
    (the brand mark's coin is filled with `var(--gold)` — the same colour as its own tile —
    so it reads as a cut-out and tracks dark mode for free). Template's `▥` swapped for `⧉`,
    since `▥` was nearly indistinguishable from Records' `▤` right below it. **How the
    favicon was chosen**: rendered each candidate to a canvas at true 16/20/32px and
    upscaled 8x with `image-rendering:pixelated`. Judging a favicon from a large preview
    tells you nothing about what survives at tab size — worth repeating for any future
    icon work. **Superseded** — both are now plain line art (a stroke-only jar with a
    dollar sign, same drawing for favicon and sidebar). The filled versions turned to mush
    at 28px; strokes survive it. Same canvas-upscale method picked the replacement.
19. **Undo now covers transaction assignments.** `pushUndo('month', …)` snapshots
    `txAssignments` alongside `monthData`, because they change together but only the latter
    was captured — so undoing an unassign restored the item's amount while leaving the
    transaction detached. Fixes undo for assign/exclude too.
20. **Account settings reworked**: one "Tabs & features" section (a 4-way Both/Phone/PC/Off
    control per feature, replacing a separate on/off list plus a per-platform list), two
    columns on wide screens, name auto-saves as you type, and no Close button (the corner
    × does it). Email/password deliberately still need an explicit press — per keystroke
    they'd email a confirmation to a half-typed address or set the password to a prefix.
    Hidden tabs no longer flash on load: the hidden set is cached in `localStorage` and
    applied as a `<style>` before first paint, the same trick the theme already used.
21. **Up tab**: no page scroll and no visible scrollbars. Three separate causes, in order —
    a tooltip with no positioned ancestor hanging below the fold, a `UP_TX_LIST_MIN_HEIGHT`
    floor too high to shrink past once the savers grid wrapped, and stale
    `.up-tx-list::-webkit-scrollbar` rules *below* the hide rule that re-widened it. The
    list is re-capped by a `ResizeObserver` on the elements beneath it, since they settle
    after the initial sizing runs (async `/accounts` fetch, income chip, transfer banner).
22. **Savers drag to reorder**, default highest balance first (`saver_order`). Mouse/pen
    only — on touch that gesture is how you scroll down to reach them.
23. **Recurring costs replaces Ballet**: an arbitrary list, each row with its own cycle
    length in weeks, syncing to the template item sharing its name (the Monthly Costs
    contract) instead of one hardcoded name. The admin grant and the "Flexible Tracker"
    alias are both gone; it's an ordinary self-service feature. Set-aside maths unchanged.
24. **MTG actual revenue**: profit and totals now come off what a card actually sold for,
    with expected kept as an estimate. `actual_revenue` is nullable on purpose — blank
    means "not sold yet" and stays out of the revenue total, unlike a real 0.

## Known open items

- **No outstanding schema migrations.** `monthly_costs.round_to` (item 77) was missing for four
  months and was **verified applied from this machine 2026-11-30**, not taken on report: `200 []`,
  against `cost`/`name`/`sort_order` as controls and an invented `zzq_invented_control` still
  correctly answering `400 42703`. A probe before the run had it failing `400 42703` too, so the
  pass is a real change of state rather than a probe that cannot tell.
- **Every declared column was checked, not assumed, 2026-11-30.** All 134 column names
  `supabase/schema.sql` declares, across all 17 tables, were probed with the anonymous REST select
  below; `round_to` was the only one missing, and the invented control correctly failed, which is
  what makes the 133 passes mean anything. That sweep is cheap — parse the create-table blocks out
  of schema.sql and loop — and it is worth doing whole rather than one column at a time, since the
  thing you don't suspect is exactly what this finds.
- `months.goal_transferred` (item 76) was **verified from this
  machine 2026-11-28**, not taken on report: `200 []` against the `goal` and `income_emoji` controls,
  and an invented `zzq_invented_control` correctly answering `400 42703`, which is what makes the
  passes mean anything.
- Everything added over 2026-11-23/24 — the `month_closes`
  table and `annual_income`, `pay_cadence_days`, `goal_saver_account_id`, `excess_saver_account_id`
  on `user_settings` — was **verified from this machine rather than taken on report**: each
  against known-good controls plus an invented name that correctly answers `400 42703`, and
  `month_closes` also against an anonymous POST rejected with `42501` like a control table, row
  count still 0. Use the REST probe under "Schema migrations" rather than believing this line —
  the first reported run of `month_closes` had silently rolled back, and only the probe caught it.
- **Ballet was not carried into Recurring costs.** The user chose to start fresh, so
  `recurring_costs` began empty while their old values still sit in the untouched
  `public.ballet` row. They were given both options (re-add it by hand, or an `insert …
  select from public.ballet` to copy it across) — worth checking which they did before
  assuming the row exists.
- The project-management **task list tool** (`TaskList`/`TaskCreate`) holds the 2026-08-13
  six-feature batch (all completed). Safe to clear for a fresh batch — nothing depends on
  its history.
- `README.md` step 7 still tells a new setter-upper to add `SUPABASE_URL`/
  `SUPABASE_ANON_KEY` as GitHub repo secrets for the keep-alive workflow — this is now
  **stale/wrong** per the fix in point 6 above (values are hardcoded in the workflow
  file directly, no secrets needed). Worth fixing the README if you're in there anyway,
  though it wasn't flagged as urgent.

## Bugs found only by testing in the browser (not by reading code)

Worth knowing these exist as a class, since static review missed all of them:
- The `#inlinePanelHost`-is-a-sibling-not-descendant issue (item 4 above).
- The `findCatItemByName` truthy-empty-object issue (item 5 above) — was found by
  actually reproducing a stale-merchant-rule scenario in the test harness after static
  analysis of every `.amount` property access in the file failed to find it; the real bug
  turned out to be a different shape of crash entirely (`.item` being undefined, not
  `.attributes`).
- The CSS specificity bug on the login page's primary button (item 9 above) — invisible
  by pure code reading, obvious the moment it was screenshotted.
- The "un-excluding a transfer transaction is a no-op" bug (item 11 above): the
  un-exclude button `delete`d the transaction's assignment entry outright, which made it
  indistinguishable from "never seen" to `autoApplyTxRules()` — which then immediately
  re-excluded it on the very next render. Static reading of the un-exclude handler in
  isolation looked correct; only became obvious by actually clicking Excluded → un-exclude
  in the test harness and checking whether the button state survived a re-render.
- **The mobile "two scrollbar thumbs" / "scroll range shrinks depending on where you
  start dragging" bug** — this took roughly seven fix attempts across a very long session
  before landing on the real cause, and is worth reading in full if it ever resurfaces.
  The actual bug: per the CSS Overflow spec, if one of `overflow-x`/`overflow-y` is set to
  a non-`visible` value and the other is left `visible` (explicitly or by default), the
  `visible` axis's *computed* value silently becomes `auto` instead — confirmed via
  `getComputedStyle`, not visible from reading the source CSS. Any element that sets only
  one axis is a latent independent scroll container waiting to happen the moment *any*
  content — including invisible content — extends past its box. Two real instances found
  this way:
  1. `#viewPagerViewport` (wraps the entire swipeable pager, every tab) — only
     `overflow-x:hidden` was set; `overflow-y` computed to `auto`, making the whole pager
     wrapper a second, independent, touch-scrollable region layered on top of the page.
  2. `.chart` (`#dashChart`, the Dashboard bar chart, mobile only) — only
     `overflow-x:auto` was set (for horizontal panning). `overflow-y` computed to `auto`,
     and each bar's `[data-tip]::before` tooltip (`position:absolute; top:100%`, invisible
     via `opacity:0` until real `:hover`) extended past the box, giving it genuine
     scrollable overflow nobody could see.
  Six earlier fix attempts (touch axis-lock tuning, `overscroll-behavior-y:none`, a
  ResizeObserver→rAF→ResizeObserver detour, `position:sticky`→`fixed` on the sidebar,
  removing nested scroll from `.rec-table-wrap`/`.up-tx-list`) were all real, individually
  correct fixes for real problems — none of them were this bug, which is why the user kept
  reporting "still happening" after each one shipped. **What finally worked**: stop
  reasoning from the CSS and instead sweep the live DOM for ground truth —
  `document.querySelectorAll('*')`, check `getComputedStyle(el).overflowY/overflowX` for
  `auto`/`scroll`, and flag anything where `scrollHeight > clientHeight` (or the `-Width`
  equivalent) is actually true. This finds every real independently-scrollable element on
  the page in one pass, with zero guessing about which element or which tab. If a scroll
  bug like this ever comes back, run that sweep first, on every tab, before touching any
  more CSS.

Moral: for anything visual or stateful, screenshot/exercise it — don't just confirm the
code "looks right." For scroll-container bugs specifically, don't reason from the CSS at
all — sweep the live DOM for elements with real `scrollHeight > clientHeight` first.

- **The Up tab's leftover ~48px of page scroll** (2026-08-13) — a second instance of the
  `[data-tip]::before` tooltip bug that had already bitten `.tf-toggle-btn` once (see item
  9's "Gotcha" above). `#upChooseIncomeBtn`'s tooltip is `position:absolute; top:100%`, but
  `.mini-btn` had no `position:relative`, so it anchored to a distant ancestor and laid out
  as real content far below the fold — creating genuine page scroll on a tab whose
  transaction list was already correctly capped. Two rounds of "make `sizeUpTxList()`'s
  arithmetic more correct" (adding `.wrap`'s real 80px bottom padding, then measuring the
  overflow directly) both failed to find it, because the extra height was never coming from
  the list. **What worked**: binary-searching the live DOM — walk `#upContent`'s children,
  `display:none` each in turn, re-read `document.documentElement.scrollHeight`, and see
  which one changes it. That named the culprit in one pass with no CSS reasoning at all.
  Generalise: when "the page is taller than it should be," don't compute what the height
  *ought* to be — hide things until it changes. And if a `[data-tip]` element ever seems
  involved, check its nearest positioned ancestor first; this is now the third instance.

25. **Day-apportioned items carry a goal AND a spent figure.** Groceries and every Monthly
    Costs item (Public Transport, rent, internet) are apportioned over the days *remaining*
    in the month, so their amount is a target for what's left — a different quantity from
    what has already been spent on them. Two writers used to fight over that one number:
    `syncAmountEverywhere()` set it to the apportioned goal on load, then
    `applyTxAmountToItem()` overwrote it with the month's actual spend the moment a
    transaction landed, and the next load put it back. The row now shows both — the goal in
    the input, spend beneath it (`.amt-spent`, computed live from `getTxsForItem`, never
    stored) — and `isApportionedItem()` keeps transactions off the goal in
    `applyTxAmountToItem`, `reverseTxAssignmentIfSameMonth`, the focusout floor, the
    paperclip's "stale" state and the panel's "Set to $X". Plain items are untouched and
    still follow their transactions. **Totals still run off the goal**, not the spend.
    Tech and Recurring sync flat monthly figures, so they're deliberately out of scope.
    **That last sentence was wrong and was corrected 2026-08-24.** Reported as "it's not saving
    me setting Ballet to the sum of its transactions" — Ballet is synced from Recurring costs,
    so the ledger edit saved and the next sync overwrote it. The flip-flop isn't specific to
    day-apportionment; it applies to ANY item whose amount is owned by a source table.
    `isSourceSyncedItem()` (`!!tplSourceFor(name)`) now gates the amount-ownership decisions —
    `applyTxAmountToItem`, `reverseTxAssignment`, the focusout floor, the paperclip's stale
    badge and the panel's "Set to $X" — while `isApportionedItem` stays for the things that are
    genuinely about day-apportionment (`settleApportionedItemsIfPeriodClosed`). Tech and
    Recurring rows now also show the `.amt-spent` figure, which is what makes the gap legible
    instead of looking like a failed edit. Verified: Ballet keeps its synced amount through a
    landing transaction and a hand-typed value and offers no fix button, while an ordinary item
    still follows its transactions, still floors on focusout and still offers the button.
    **Generalise**: an action the app will silently undo on the next load is worse than no
    action — don't offer it.
39. **One settle rule for every source-synced item, keyed on the PERIOD.** Asked for explicitly:
    while a period is open, a source-synced item's amount is the GOAL its table says (day-
    apportioned for Groceries/Monthly Costs, flat for Tech/Recurring) with spend shown beneath;
    once the period closes the amount becomes what the period actually cost.
    `settleApportionedItemsIfPeriodClosed` → `settleSourceItemsIfPeriodClosed`, now gated on
    `isSourceSyncedItem` rather than `isApportionedItem`, so Tech and Recurring settle too.
    The important half is `isClosedPeriod()`, used by BOTH the settle and
    `syncAmountEverywhere`. They previously disagreed — settle asked "is this the current
    period", the sync asked "is this a past calendar month" — so for the days between payday and
    month end in paycycle mode the settle wrote actuals and the sync wrote the goal straight back
    over them. One test now, so a closed period keeps what it cost.
    `isClosedPeriod` is deliberately `key < todaysEffectiveMonthKey`, NOT `!isCurrentPeriod`: a
    FUTURE period isn't closed, it just hasn't started, and must still take its goal from the
    source tables. Verified — July (closed) settled to actuals including Ballet at its real $120
    and survived a re-open without the sync clobbering it; August (open) showed goals with spend
    beneath; September (future) took full goals rather than settling to zero.

26. **Closed periods settle to actuals; deleted items release their transactions.** Two
    follow-ons to 25. `settleApportionedItemsIfPeriodClosed()` runs from `switchToMonth` and
    from the rollover branch in `renderUpTxList`: once `isCurrentPeriod()` is false there are
    no remaining days to apportion over, so an apportioned item's amount is rewritten to its
    transactions' total — otherwise it stays frozen at whatever slice of the month was still
    ahead the last time the app was open (open it on the 28th and Groceries is stuck at three
    days' worth). Only for items that HAVE transactions; one that never had any is left alone
    rather than zeroed on no evidence. The `.amt-spent` figure hides itself once goal and
    spend match, so a settled month doesn't print the same number twice.
    `releaseTxsForDeletedItems()` runs on item and category delete: it `delete`s the
    assignments outright rather than using the `unassignedManually` marker, because that
    marker means "the user chose this, leave it alone" and these specifically need re-guessing.
    They come back as guesses in the Up tab. Note the merchant rule is deliberately NOT
    removed — it targets by name, and the item usually still exists in the template and other
    months, so the rule is still valid there; `findCatItemByName` returning null keeps it from
    resolving in the month where it was deleted.

27. **Pay-cycle dividers in the Up transaction list.** In paycycle mode (and only with an
    income source linked), the list marks where each cycle starts and ends. Boundaries come
    from `payCycleStarts()` → `getIncomeSourceOccurrences()`, i.e. from ALL of
    `upTransactions`, never from the filtered list — searching "coles" hides every pay
    transaction and the cycle each remaining result belongs to still has to be right.
    `payCycleForTime()` maps a timestamp to its cycle; a cycle is named for the budget month
    it funds (`addMonths(start, 1)`, same rule as `recomputeEffectivePeriod`), so "28 Jul –
    27 Aug" reads as "August 2026 pay cycle". Desktop was a flat list with no headers at all,
    so `renderUpTxFlat()` adds cycle dividers as its only grouping. Mobile already grouped by
    calendar month over date; in paycycle mode the top level becomes the cycle instead —
    nesting was not an option, a cycle straddles two calendar months and the two headers would
    have cut each other in half. Group totals count only what's currently visible, so they
    agree with an active search rather than contradicting it. Transactions older than the
    earliest pay loaded get an honest "Before your earliest loaded pay" header rather than a
    guessed cycle. The accent rule along a header's top edge IS the boundary marker, hence
    `:first-child` deliberately has none — there's no boundary above the top of the list.

28. **Overflow: spending past an item's template cap lands on another item.** Set per template
    item via the `⤵` button on the Template tab (`item.overflowTo = {categoryName, itemName}`) —
    it lives there because the cap IS the template amount. `routeThroughOverflow()` runs in
    `autoApplyTxRules` only: a manual assignment always lands where it was pointed. The whole
    transaction moves (never split) so `txAssignments` keeps one item per transaction, which
    the paperclip list, the spent figure and "set to total" all depend on.
    **The bit worth understanding**: "for the rest of the period" needs the capped item to STAY
    over its cap, but a diverted transaction doesn't land on it, so its own spend drops back
    under and it would start accepting again. `overflowedTxIds` on the month item records what
    was diverted out of it, and `periodTotalAgainstCap()` = own spend + diverted. It's stored on
    the item (months.categories is JSONB) rather than as a column on `tx_assignments`
    specifically to avoid a migration — that table has fixed columns, so anything extra put on
    an assignment is silently dropped on the next load. That's also why the panel's "overflow
    from X" label is derived from `overflowedTxIds` and not from a field on the assignment.
    The list self-heals: an id whose assignment is later excluded, or moved back onto the item
    by hand, stops counting — so no bookkeeping is needed at the various unassign sites.
    A template amount of 0/blank is "no budget set", not a cap of nothing, so it never
    overflows. Single hop by design; chaining would need one transaction attributed to several
    caps at once and nothing asked for it. The period is whichever mode is selected, free —
    assignments are stamped with the effective month key, so paycycle mode caps per cycle.
    The **guesser** honours the cap too: `findGuessForTx()` is now a thin wrapper that runs
    `findRawGuessForTx()`'s answer through `routeThroughOverflow()`, so merchant, amount-match,
    past-assignment and saver-name guesses all inherit it without editing each strategy's
    return. The chip shows the overflow target (`⤵`, dashed border) and explains itself in its
    tooltip. `overflowFrom` rides on the guess into `data-guess-overflow-cat/-item` so
    `confirmTxGuess()` can call `noteOverflowed()` against the item it was diverted FROM —
    without that the capped item's own spend stays under the cap and the next transaction gets
    guessed straight back onto it.

29. **Covers that still count.** A "Cover from X" transfer normally means an expense was
    reimbursed and shouldn't count (see item 13). That's wrong when the covering saver IS the
    budget for that item — money out of a Going Out saver to pay for dinner is the dining
    budget being spent, not somebody paying you back. `coverCountsFrom: [source names]` on the
    TEMPLATE item exempts it; `coverIsExemptForTx()` gates the auto-exclude branch in
    `autoApplyTxRules`. Per item and per source on purpose: Groceries covered from the same
    saver still excludes. Stored on the template item because it's a fact about that item AND
    because `month_template.categories` is JSONB — `user_settings` has fixed columns, so a
    global preference would have needed a migration for no gain.
    The toggle is the shield icon on the covered transaction itself (`coverIconHtml`, now a
    button — filled = counts, hollow = excluded), since that's where you notice the problem.
    It resolves the item via `intendedTargetForTx()`, which reads `existing.catId` through
    `findCatById` rather than `existing.categoryName` — categoryName is NOT a column on
    `tx_assignments` and is gone after a reload. Toggling deletes the assignment so
    `autoApplyTxRules` re-decides from scratch; an excluded entry otherwise reads as settled
    and outlives the change meant to undo it. The incoming cover transfer stays excluded either
    way — it still isn't income.

30. **Saves survive a refresh now.** Reported as "assigning transactions then refreshing often
    doesn't save". Two separate causes, both real:
    (a) `scheduleSave()` debounces the month write 500ms and **nothing flushed it on unload** —
    no `beforeunload`/`pagehide` handler existed at all, so refreshing inside that window threw
    the work away. (b) `db.saveTxAssignments` did DELETE-all then INSERT-all: two sequential
    requests with a gap in which the table was **empty**, so an unload or a failed insert
    between them wiped every assignment. Now an upsert (PK is `(user_id, tx_id)`) plus a
    targeted prune driven by `lastSavedTxIds`, so the worst an interruption leaves is a stale
    row and the ordinary save issues no delete at all.
    **Firing the pending saves on pagehide is NOT sufficient and this was proven, not assumed**
    — the request is async and the page is torn down before it completes; a reload 100ms after
    assigning still lost everything with only that fix in place. What works is synchronous:
    `stashUnsavedState()` parks month + template + txAssignments in `localStorage` on
    pagehide/visibilitychange, and `replayStashedSave()` writes it to the server on the next
    load, before `loadEverything()` so nothing has to reconcile against already-loaded state.
    That also covers a crash or a killed tab, which no unload-time request would survive. The
    stash is ignored if `userId` doesn't match (another account on the same browser), dropped
    if corrupt, and cleared on any successful save so it can never replay stale state over
    newer work.
    Testing note: this is only reproducible with a harness whose fake db has **real latency and
    a backing store that survives reload** (localStorage). A synchronous in-memory `_fakeDb`
    cannot show a persistence race at all.

31. **One search box in the assign-transaction modal.** It used to have two inputs — a search
    over existing items, and a separate "create a new item" row (category dropdown + name +
    button) with its own suggestion list. Now `#txAssignSearch` is the only field: typing
    filters existing items AND appends a `Create “<term>” in…` section listing every category,
    one click to create-and-assign. The old create-name box's last-month suggestions were
    folded in as a "From last month" section (only for categories that still exist this month,
    so a suggestion always has somewhere to go); picking one recreates it with its original
    name. The modal focuses the search on open — done after `.show` is added, since
    `.modal-overlay` is `display:none` until then and `focus()` on a hidden element is a no-op.
    Deleted with it: `renderTxAssignNameSuggestions`, `populateSimpleSelect`/`resetSimpleSelect`/
    `getSimpleSelectValue`, `SIMPLE_SELECT_WRAP_IDS` and its two branches in the shared
    `.custom-select` click handler (the date pickers use that handler too — they still work,
    verified). Net −53 lines.
    **Testing gotcha worth knowing**: `stashUnsavedState()` (item 30) faithfully carries
    in-memory state across a reload, so a harness reload replays whatever the PREVIOUS test
    left. `localStorage.clear()` alone doesn't help, because `location.reload()` fires
    `pagehide` and re-stashes on the way out. Set `authUserId = null` first — the stash bails
    without it — then clear and reload.

32. **`switchToMonth` wrote the outgoing month's pending save into the INCOMING month.** Found
    while chasing a second "refreshed and some still didn't save" report, and it is a
    corruption bug, not just a loss one: `switchToMonth` set `settings.currentMonth = key` as
    its first statement, but `saveCurrentMonth()` reads that same variable. A debounced save
    still in flight for the month being left therefore fired against the NEW key. Proven in the
    harness — August's $99 landed in July, and August kept 0. It now flushes (`await
    saveCurrentMonth()`) before touching `settings.currentMonth`. Worth remembering as a shape:
    **any debounced write whose target is read from mutable global state at fire time, not
    captured at schedule time, is a bug waiting for the state to change under it.** Also
    stopped `saveTxAssignments()` clearing the stash from item 30 — the stash protects month
    data and assignments together, so clearing it when only the assignments had landed dropped
    the safety net while the month write was still pending or failed. `saveCurrentMonth()`
    clears it now, on success only.

33. **Re-picking the item a transaction was already on doubled that item's amount.** Found by
    accident while verifying the save log — a harness figure read 90 where 45 was expected.
    `assignTxToItem` called `reverseTxAssignmentIfSameMonth` (which decrements `item.amount`)
    and then `applyTxAmountToItem`, which *overwrites* that amount with
    `getTxsForItem(...) + amt`. The old assignment was still in `txAssignments` at that point,
    so the transaction was counted twice and the reverse was irrelevant. Stabilised at exactly
    one extra copy — permanently wrong, never growing, which is why it could sit unnoticed.
    Fixed by `delete txAssignments[txId]` after the reverse and before the recompute.
    Moving a transaction to a *different* item was always fine; only re-picking the same one
    was affected.
34. **Save diagnostics.** `startSaveDebug()` / `dumpSaveLog()` / `stopSaveDebug()` in the
    console. Off unless `localStorage.debugSaves === '1'`. Writes each step (tx.save.start/ok/
    FAILED, month.save.*, pagehide, stash.written, stash.replay.*, tx.load, month.switch) into
    `localStorage.saveLog` **rather than the console, deliberately** — the moment worth seeing
    is the one that tears the page down and takes the console with it. Keep this: two of the
    three save bugs above were only pinnable with a record that survived the refresh.

35. **THE actual "refreshed and it didn't save" bug: Supabase caps a REST response at 1000
    rows.** `loadTxAssignments` did a plain `.select('*')` with no paging. Once
    `tx_assignments` passed 1000 rows (the user's was at 1003 when the save log finally caught
    it), every load silently returned the first 1000 and dropped the rest. **No error, no
    failed save** — the save log showed `tx.save.ok` at n=1003 every time, because saving was
    never the problem. The rows were on the server the whole time; the app just never read
    them. They surfaced as transactions that came back unassigned, i.e. "some didn't save".
    Nothing was destroyed: the prune in `saveTxAssignments` compares against `lastSavedTxIds`,
    which was also truncated, so `gone` stayed empty and no delete ever fired.
    Now paged via `.range()`, advancing by `rows.length` so it's correct whatever the cap
    actually is, stopping on an empty page, and `.order('tx_id')` because `range()` without a
    stable sort can overlap or skip rows between pages. Verified against a mock enforcing the
    real cap: 1247 rows, recovered in 3 requests, versus 1000 for the old shape.
    **Generalise**: any `.select()` on a table that grows per-transaction needs paging. The
    next candidate is `tx_rules` (one row per merchant); everything else is single-row or a
    hand-maintained list. And the lesson that cost three wrong fixes: **three plausible
    theories in a row were wrong because the failure was in the READ path while every symptom
    pointed at the WRITE path.** The save log (item 34) is what broke the deadlock — it showed
    saves succeeding, which is what finally moved the search to loading.

36. **One transaction counted in two months at once.** `reverseTxAssignmentIfSameMonth` did
    exactly what its name said — a prior assignment belonging to a different month was skipped,
    because that month's items aren't the ones in memory. So re-pointing a transaction across a
    month boundary left the old month still counting it: one $45 dinner read as $45 in August
    AND $45 in September. **Pay-cycle mode hits this constantly**, because the period rolls over
    mid-calendar-month and anything near the boundary gets re-pointed across periods; calendar
    mode hits it whenever you switch month and reassign. Renamed to `reverseTxAssignment`, and
    the cross-month case now loads that month, decrements the item and saves it via
    `reverseTxAssignmentInOtherMonth()` — deliberately NOT awaited, since it repairs a month
    that isn't on screen and must not make the click wait on a round trip; failing leaves that
    month exactly as it already was. The apportioned-item guard applies there too (a goal that
    was never incremented must not be decremented). Covers exclude as well as reassign, since
    `excludeTx` shares the same reversal.
    Also fixed a regression from item 33: `assignTxToItem` deleted the old assignment *before*
    resolving the target, so a target that didn't exist left the transaction unassigned as a
    side effect. It resolves the target first now, and touches nothing until that succeeds.
    **Known limit**: if the user switches to the month being repaired while the async write is
    still in flight, their freshly-loaded copy can overwrite the repair. Narrow, and it loses
    the correction rather than corrupting anything.

37. **Pay-cycle mode auto-assigned by CALENDAR month, not by cycle.** Found by deliberately
    auditing the periodMode feature rather than from a report. `autoApplyTxRules`'s guard was
    `dateToKey(tx.createdAt) !== settings.currentMonth`. The old comment called the fallout "a
    transaction right on a period boundary may fall outside" — measured, it is every
    transaction between the pay landing and the end of that calendar month, i.e. **three or
    four days of every single cycle** with a pay around the 28th. Both directions were wrong:
    a 30 Jul transaction (August cycle) did NOT assign while August was open, and DID assign
    into July while July was open. `periodKeyForTx()` now answers "which budget period does
    this transaction belong to" — calendar month in calendar mode, and in paycycle mode the
    cycle it falls in named by `addMonths(cycleStart, 1)`, the same rule
    `recomputeEffectivePeriod` uses, so the two can never disagree. `payCycleStarts()` returns
    [] unless paycycle mode AND an income source are set, so **calendar mode is byte-for-byte
    unchanged** (verified: $20/$70 before and after).
    Also fixed while in there: the balance bar's "Not counted — viewing a different period"
    note was the LAST branch of its ternary, so it only ever showed for a live Up balance. With
    a manual or remembered balance a closed period showed a balance with nothing saying it
    wasn't in the total. The maths was always right; only the caption was missing.
    **Still calendar-keyed on purpose**: `canJoinTransferGroup` (the saver-batch window). The
    batch happens around the 1st, where calendar month and cycle agree, and its sibling
    `inAutoWindow` computes from the transaction's own calendar month start — changing one
    without the other would split the batch. Revisit only if a batch lands between a pay and
    month end.

38. **Toggling periodMode now re-files already-assigned transactions.** Before this, switching
    calendar↔paycycle changed only the dividers, which period counts as current, and how NEW
    transactions file — the stored `monthKey` on existing assignments never moved, so the
    ledger sat still and the toggle looked like it did nothing. `findMisfiledAssignments()`
    compares each loaded transaction's `periodKeyForTx()` against its stored `monthKey`;
    `refileAssignmentsToCurrentMode()` moves them AND adjusts both months' item amounts —
    re-stamping alone would leave the old month still counting the money and the new one still
    not. Destination items are matched by category name + item name (ids are per-month), with a
    fallback to the item name anywhere in the month, because a category id from another month
    often doesn't resolve at all. Income keeps its first-pay-replaces-the-estimate rule, and
    apportioned goals are never touched. Anything unplaceable is left exactly as it was and
    counted into the toast.
    **Confirmed, not silent** — it rewrites stored amounts across several months at once, which
    is precisely the shape of the bug that once buried a year of transactions in the wrong
    month (see Data repairs). Declining still switches the mode, it just skips the re-file.
    Verified reversible: calendar→paycycle moved $200 from July to August, back again restored
    it exactly, and a pre-payday transaction stayed put in both directions.
    **That "only what's loaded" limit is gone (2026-08-24).** It was never real: `tx_date` IS a
    column, so every stored assignment carries its own date. `periodKeyForDate(date, starts,
    strict)` judges from that, `periodKeyForTx` is now a one-line wrapper over it, and
    `findMisfiledAssignments` no longer looks in `upTransactions` at all — a whole period
    re-files whether or not its transactions are on screen. `starts` is hoisted out of the loop
    because `payCycleStarts()` re-scans and re-sorts `upTransactions` on every call.
    What genuinely still needs the Up tab is the pay dates themselves: in paycycle mode a
    transaction older than the earliest loaded pay can't be placed in a cycle. `strict` makes
    that return null instead of silently falling back to its calendar month, and those are
    reported in the confirm dialog rather than moved somewhere plausible. Assignments with no
    stored date at all get the same treatment. Calendar mode always has an answer, so strict
    never bites there.
    **And that dependency is now handled too (2026-08-24).** Reported as "it changed only the
    transactions loaded into the Up tab". Measured on real data: `pay dates known: ['2026-07-31']`
    — ONE payslip — so `would move: 0, cannot place: 243`. Cycle boundaries ARE pay transactions,
    so a period is unplaceable unless the pay that started it is loaded. `ensurePayDatesBackTo()`
    now fetches the missing ones before the moves are worked out, triggered off the oldest
    assignment date, and caches the result in `localStorage` (`payDates`, keyed on userId AND
    income source, so re-pointing the source invalidates it). `payCycleStarts()` merges the cache
    with whatever `upTransactions` holds. `loadTransactionsForRange` gained optional
    `pageSize`/`maxPages` — its fixed 20×50 stops at 1000 transactions, well short of a year for
    a daily card user — defaults unchanged so existing callers are untouched.
    Verified with a mock Up API holding six months of payslips while the tab held only the
    latest: before, 1 move and 4 unplaceable; after one fetch, five pay dates recovered, all 5
    transactions moved, and a second toggle re-filed from cache with **zero** further fetches.
    **Follow-up, reported as "it warns me but changes nothing":** the first version skipped any
    transaction whose item didn't already exist in the destination month, which is the common
    case — a line that only ever existed in one month has no counterpart in the other. Measured
    on real data: income moved (−$4,692.47) while every spending transaction was skipped, so
    cost moved by exactly 0.00. It now CREATES the missing line (and its category, copying the
    source category's name and emoji) rather than skipping, since a re-file that silently drops
    most of the work is indistinguishable from doing nothing. The category-name preference also
    falls back to searching every category instead of giving up on the preferred one. Verified
    symmetric: paycycle→calendar creates `mtg deck` + `Work` in July and empties August's,
    toggling back restores exactly, and the created lines stay at 0 rather than vanishing.

40. **Crossed-off rows sink to the bottom.** `itemsForDisplay()` sorts charged rows last at every
    render site (the group render, both partial category re-renders, and income). **Display
    only** — the stored order is untouched, and `Array.sort` is stable so everything keeps its
    relative position within the outstanding and crossed groups.
    `toggleItemCharged` deliberately does NOT re-render inline: it toggles the class so the
    strike-through animates in place, then `scheduleChargedResort()` re-renders that category
    420ms later (just past the `.38s` `.leaf-name::after` transition). Re-rendering immediately
    swaps the row out from under its own animation. Debounced per category so crossing several
    off in a row settles once.
    Dragging still works: `syncItemOrderFromDOM` writes the DOM order back, so after a drag the
    stored order simply becomes the displayed one — verified nothing is lost and re-rendering is
    idempotent. Dragging a crossed-off row above an outstanding one settles back down on the
    next render, which is the intent rather than a bug.

41. **Undo covers crossing an item off**, and **a re-file highlights what it changed.**
    `toggleItemCharged` was the only month-level edit that never called `pushUndo` — "Uncross
    all" already did, so undo covered wiping every cross but not the click that made one. The
    snapshot goes in after the item is resolved so a click that hits nothing leaves no entry.
    `flashChangedItems()` marks the rows a toggle-driven re-file actually changed
    (`.just-changed`), collected in `refileAssignmentsToCurrentMode` for the OPEN month only —
    source ids captured before they're overwritten, destination after. Each row clears on its
    own `pointerenter` (per row, so finding one doesn't wipe the rest) and anything unvisited
    clears on a 5s timer.
    **Two testing traps worth remembering here.** `getComputedStyle` right after adding a class
    returns the MID-TRANSITION value — `.lrow` already transitions `background-color` over .15s,
    so the highlight read as transparent and looked broken when it wasn't. Set
    `style.transition='none'` to read the settled value. And the `javascript_exec` round-trip gap
    is longer than 5s, so a two-call test of the timer always shows it already cleared — drive
    toggle, hover and timeout in ONE call. (Same class of gotcha as the remember-popup, already
    noted above.)

42. **Toast redesign + a loading state, and rows slide when they re-order.**
    `toast(msg, {loading:true})` keeps the toast up with an indeterminate bar until something
    replaces or dismisses it — no timeout in that case, since auto-hiding partway through would
    claim the work had finished. `dismissToast()` for the declined path. Used around both halves
    of a mode toggle: the payday lookup and the re-file itself. The bar is indeterminate on
    purpose — the cost is a network round trip of unknown length, so a percentage would be
    invented. Visually it went from a flat square full-bleed bar (which read as browser chrome)
    to a rounded, shadowed, width-capped card; `--ink`/`--paper` already invert with the theme.
    `captureRowTops`/`playRowMoves` FLIP the rows when a crossed-off item changes position.
    **Keyed by item id, not by element** — the existing `flipCaptureGroups` keys on nodes, which
    is fine for categories that survive a render but useless here, where `innerHTML` is replaced
    and every row is a new node.
    **It deliberately does NOT use `requestAnimationFrame`** (unlike `flipPlayGroups`): rAF
    doesn't run in a backgrounded or non-compositing tab, which would leave every moved row
    frozen at its OLD position with an inline transform until the tab came back. A forced
    reflow (`void el.offsetWidth`) between the start and end states sets the final state
    synchronously, so the worst case is the travel not being seen rather than the list being
    left visibly wrong. Inline styles are cleared on a timer, not `transitionend`, which never
    fires when the transition didn't run.
    Verified with `getAnimations()`: real `transform` transitions running from each row's old
    offset, all settled to `none` afterwards.

43. **Up timeframe survives a refresh**, and **the saver batch stops clobbering existing links.**
    `saveUpTimeframePrefs`/`restoreUpTimeframePrefs` persist `upTxTimeframe` plus the custom
    from/to dates in `localStorage`. A view preference, not data — so no `user_settings` column
    and no migration, and per-browser is the right scope for "which slice of history am I
    reading". Restore runs BEFORE `refreshUpData()` in init so the restored range is what gets
    fetched, rather than 'all' being fetched and immediately replaced; the duplicate
    `populateCustomDateSelects` calls later in init were removed because re-populating the lists
    drops the restored `.selected` markers.
    The saver batch: `isTransferNormalised` used to require that EVERY transaction on the target
    item belong to the batch. An item that also held something assigned by hand therefore never
    registered as settled — so the transfer was re-offered on every render, and each commit ran
    the "detach anything else hanging off this item" step, silently unlinking that manual work
    and dropping its value from the amount. The exclusivity test is gone, nothing is detached
    any more, and the amount is set to `spentOnItem()` (everything linked) rather than just the
    batch's share — skipped entirely when a source table owns the amount. `batchIds` fell out of
    both signatures, which also removes an expensive `transferBatchCandidates()` fallback.
    Verified: an Education saver holding a hand-linked $25 kept it through a commit and came out
    at $85 with the $60 transfer, both transfers then read as settled, and a second commit
    changed nothing.
    **Testing note**: a batch needs at least TWO adjacent transfers — a single one is never a
    group, so a one-transfer harness silently tests nothing.
    **Follow-up: the banner counted the whole run.** Reported as "it suggested to link and cross
    off transactions that had already been crossed off". The diagnostic showed 14 of 15 settled,
    with only Ballet outstanding (`crossedOff: false`) — so the batch was right, but said "15
    transfers look like the start of this month's saver batch", which reads as none being done.
    The whole run still stays on screen (a settled transfer among unfinished ones shouldn't
    punch a hole in the group), but the wording now leads with what's left: "1 of 15 … still to
    link — the other 14 are done", and the button becomes "Link & cross off 1".
    Also confirmed from that same table: Tech replacements showed `itemAmount 116.67` vs
    `linkedTotal 125` and still read as settled, which is `isSourceSyncedItem` doing its job —
    its table owns the amount, so it will never equal the transaction total.
44. **"Since last pay" persists too.** Item 43 saved `upTxTimeframe`, but the pay-cycle filter is
    a separate control — `handleTimeframeBtnClick` explicitly skips those two buttons and
    `applyPayCycleFilter` owns them — so selecting one and refreshing still fell back to All
    time. Saved as `pc` alongside the timeframe and restored in two halves: state before the
    initial load, then `restoreUpPayCycleFilter()` does the fetch once `upIncomeSourceKey`
    exists, because `applyPayCycleFilter` needs it. That restored fetch REPLACES the ordinary
    one rather than running after it, or the tab loads unfiltered and then reloads.

45. **Cold-start Up load: fast, and no longer racing itself.** Three symptoms, one area.
    (a) Restoring "since last pay" took ~5s because `applyPayCycleFilter` read only
    `getIncomeSourceOccurrences()` (i.e. `upTransactions`, empty on a cold load) and so fell
    through to its six-month broad scan — up to 20 sequential requests — purely to rediscover
    paydays already sitting in the `payDates` cache. `knownPayOccurrences()` merges cache +
    loaded transactions and is now what both that filter and `payCycleStarts()` use; the broad
    scan also caches whatever it finds, so it happens at most once. Measured: first run 1 broad
    scan, every later load a single narrow fetch.
    `knownPayOccurrences` is deliberately NOT gated on `periodMode` (unlike `payCycleStarts`) —
    the Up tab's filter needs paydays whichever way the budget is being kept.
    (b) Switching to the Up tab mid-load started a SECOND, unfiltered fetch that overwrote the
    one in flight, which is why a restored filter only appeared after switching away and back.
    `upLoadInFlight` (set by both `refreshUpData` and `applyPayCycleFilter`, cleared in a
    `finally` and on every early return) makes `activateTab` leave a running load alone.
    (c) Up data feeds the ledger's badges/amounts and the dashboard, all rendered before the
    fetch lands. `applyUpDataToAllViews()` runs when a load finishes so every tab reflects it
    without needing to be visited.

46. **"Last month" only ever loaded one page.** `fetchUpTransactionsFresh`'s exhaust-all-pages
    branch tested `upTxTimeframe === 'lastmonth' || === '3'`, but the Up tab's Last month button
    is `data-tf="1"` — **no button anywhere uses `'lastmonth'`**, so the shortest range stopped
    at 50 transactions while 3 months (which nobody wanted exhaustive) loaded everything. Now
    keyed on `'1'` only, cap raised 20→40 pages. 3/6/12/all deliberately keep their Load more
    button; exhausting a year is a lot of sequential requests for a range that's usually skimmed.
    "Since last pay" loads in full by both of its routes: cold, the six-month scan already holds
    everything and it filters in memory; warm (paydays cached), the narrow fetch now asks for
    `{pageSize:100, maxPages:50}` rather than the 20×50 default that topped out at 1000.
    **Harness gotcha**: route `/accounts/<id>/transactions` BEFORE `/accounts` in a fake
    `upFetch`, or transaction requests get the accounts payload and `isValidUpTx` filters it to
    zero — which reads as "the fetch loaded nothing" rather than as a stub bug.

47. **Loading splash.** `#appSplash` covers the app until it has real data, so the first thing
    seen isn't an empty ledger filling in piecemeal. In the MARKUP and visible by default, with
    inline styles, so it's painted on the very first frame before any script or stylesheet is
    guaranteed to have applied — same reasoning as the pre-paint theme/hidden-tab caches above.
    **The design constraint is that it must always lift**, because a stuck splash locks you out
    of a budget that doesn't need the bank. So it has three independent exits: the normal one at
    the end of `init` after `waitForUpSettled(2500)`; `showAuthOverlay()`, so the sign-in screen
    isn't hidden behind it; and a 6s hard deadline armed at parse time, independent of whether
    `init` gets that far or throws. `dismissSplash()` is idempotent.
    Up is waited for but never gated on — measured: normal load lifts at ~540ms, and with an Up
    API that never responds it still lifts at ~2.5s with the ledger usable.

48. **Press-and-hold replaces the remember-this-merchant popup.** That popup fired after EVERY
    manual assignment, and dismissing it recorded nothing — so the same merchant asked again
    forever. There was no "no, stop asking" state, only "yes". Now the intent rides on the same
    gesture as the action: **tap a guess = confirm once; hold it = confirm and always remember.
    Tap the × = wrong guess, open search; hold the × = never suggest that pairing again**, and
    the search still opens so it can be assigned.
    `bindHoldAction` is pointer-based (mouse and touch identically, unlike the touch-only
    `bindLongPressReveal`), 480ms, and adds `.holding` for the whole press — the `::after` fill
    sweeping over exactly that duration is essential, since an invisible timer is how rules get
    created by accident. A completed hold sets `holdSuppressedClick` because the browser still
    fires `click` on release and the delegated handlers would otherwise run the tap action too.
    **Negative rules need no migration**: stored as ordinary `tx_rules` rows under a namespaced
    `merchant_key` of `"!key|item"`, since that column is free text. One row per blocked pairing,
    so blocking Coles→Groceries leaves Coles→Excess spend on food available. `renderTxRulesList`
    filters them into their own "Never suggested" section — otherwise they render as rules doing
    the opposite of what they do. An explicit hold-yes deletes any matching block, and vice versa.
    **The gate is whether a rule EXISTS, not `reason !== 'merchant'`** — the copy-a-past-
    assignment guess strategy also reports `'merchant'` despite there being no rule, so the old
    test silently swallowed the save for exactly the guesses worth remembering. Caught only by
    testing the hold and finding zero rules written.
    The threshold ("only above $X") option has no home in a two-state gesture, so it stays on the
    assign-modal path, which keeps the old popup.

49. **Saver interest is excluded on sight, and a late pay counts towards the next month.**
    Two unrelated asks, both in the Up attribution path.
    `isInterestTx` (credit, description `^(bonus )?interest\b`) gets the same first-time-only
    exclude as the transfer default in `autoApplyTxRules`, so the dozen small credits Up pays
    into the savers on the 1st stop needing to be dismissed one at a time. Un-excluding one
    sticks, because the un-exclude button writes `{excluded:false}` rather than deleting the
    entry (the bug from item 11 would otherwise re-exclude it on the next render — checked).
    Note these only reach `upTransactions` at all when the fetch went to `/transactions` rather
    than `/accounts/<spending>/transactions`, which is the case on a cold load, before
    `refreshUpData` has resolved the accounts list.
    The late pay: `periodKeyFor(date, isPay, starts, strict)` wraps `periodKeyForDate` and moves
    a pay from the linked income source landing in the final `LATE_PAY_DAYS` (7) of a calendar
    month into the following month. Only the income source moves — spending on the 29th is still
    that month's spending, which is what calendar mode means. It **only shifts an answer that came
    from the plain calendar month**, so paycycle mode is untouched: the cycle boundary already
    says exactly this, since the pay STARTS the cycle it funds, and shifting again would push it
    a month too far. Verified both modes agree on 28 Aug → September.
    `findMisfiledAssignments` asks the same question (via `isIncomeSourcePay(a.desc, a.txAmt)` —
    `merchant_key` is NOT a column on `tx_assignments`, but `txAmt` is stored absolute and a pay
    is a credit anyway, so the key recomputes correctly from what IS stored), otherwise a mode
    toggle would drag every late pay back a month.
    Manual assignment still files into the month on screen, so `refileLatePayIfNeeded` runs after
    `confirmTxGuess`/`completeTxAssignment` and moves it, reusing `refileAssignmentsToCurrentMode`
    — not awaited, same reasoning as `reverseTxAssignmentInOtherMonth`. That re-file gained
    `{createMissing:true}`, which starts the destination period from the template when it doesn't
    exist yet: the usual case, since a pay arrives days before the month it funds.
    It also gained the mirror of its own income rule — the first pay REPLACES the template
    estimate, so moving the last one out has to put the estimate back rather than subtract the pay
    and leave a bare 0. Without that, filing the pay forward left the month it came from showing
    income of $0 instead of its estimate. Verified: August kept its $4,000 estimate, September
    took the real $4,200, a 29 Aug purchase stayed in August, and a 28 Sep pay created October
    from the template with the pay already in it.

## Data repairs (a fix to the code is not a fix to the data)

- **229 cross-month `tx_assignments` re-stamped** (2026-08-24). Symptom reported as
  "entering the app sets Groceries to a number in the thousands" ($4,442.09). Cause was
  the cross-month auto-attribution bug fixed in `b4dbfaf` — but that commit only stopped
  *new* mis-attributions and, in the same change, hid the existing ones by having
  `getTxsForItem` skip assignments whose `monthKey` disagreed with the transaction's own
  date. `6efee66` removed that skip a day later (correctly — it left an item's amount
  counting transactions its own panel refused to list), which un-hid ~$63k of never-cleaned
  data: 229 assignments going back to 2025-06, all stamped with the then-open month.
  `applyTxAmountToItem` *sets* an item to the sum of its linked transactions, so every new
  Coles transaction re-summed the whole pile onto Groceries. Repaired in the browser console
  against live data (no `psql` here) by re-stamping each assignment's `monthKey` to
  `dateToKey(new Date(a.date))` and re-saving via `db.saveTxAssignments` — re-stamping, not
  deleting, so the Up tab's assigned badges survive and `autoApplyTxRules` still skips them.
  Re-stamped rows point at the *open* month's `itemId`s, so they read as inert in the months
  they moved to rather than showing up as stray linked transactions there.
  **The lesson worth keeping**: when a bug has been writing bad rows, guarding the write path
  fixes the future and nothing else. Ask separately what is already in the database, and
  repair it in the same change — a masking read filter is not a repair, and whoever removes
  the mask later (for good reasons) gets the original bug back with no idea why.

50. **Lines created by a transaction start crossed off**, and **Tech replacement tracks when each
    item can next be bought.** `createAndAssignItem` and the two `createMissing` branches of
    `refileAssignmentsToCurrentMode` now create the line with `charged:true` — a line that only
    exists because a transaction made it is a cost already paid. Existing lines are untouched;
    assigning onto them still doesn't cross anything off.
    Tech gained `lastPurchased` (`tech_items.last_purchased date`, **needs the migration**) and a
    progress bar from that date to date + lifespan (`techReplacementProgress`), green "Ready now"
    once due. `saveTechItems` is delete-then-insert, so a missing column would have emptied the
    table — it now drops a PGRST204-named column and retries, same shape as `saveSettings`.
    User reported running the SQL 2026-09-17 (not independently verified from here).

51. **Income source is only ever set through Choose income, and its pays file themselves.**
    Reported as "assigning a payment to a different item set it as my income source". Two causes.
    (a) Every incoming transaction's name was permanently a set/unset-income-source button, so a
    tap meant for anything else changed it. Now only live while `upChoosingIncome` is true (pressed
    Choose income, not yet picked); picking sets and leaves the mode, and the only way to unset is
    the chip's ✕. The "Incoming only" menu toggle still shares `upIncomeFilterActive` but does NOT
    enter choosing mode.
    (b) Identity was `extractMerchantKey`, i.e. the description's FIRST WORD + direction, so any
    payer starting with the same word as the pay WAS the pay — pay cycles, late-pay re-filing,
    highlighting, and the guesser copying the pay's line. `isIncomeSourcePay` now also requires
    `payerName(desc)` (letters only) to equal the saved `upIncomeSourceLabel`; every former
    `extractMerchantKey(...) === upIncomeSourceKey` site goes through `isIncomeSourceTx`, which
    also requires a credit. The pay-dates cache is keyed on the label too, so dates cached under
    the old loose match are dropped. Merchant rules still use the first-word key; only income
    identity changed.
    `incomeSourceTargetForTx` makes `autoApplyTxRules` assign the source's pays with no rule: the
    income line its earlier pays used, else the largest income line. Same period gate as every
    other auto-rule, so a late pay (last week of the month) waits until its own month is open.
    Verified: a stray tap sets nothing; ACME PTY LTD chosen → its pays go to Pay while ACME REFUNDS
    and an outgoing ACME STORE don't match; assigning the refund to Side income leaves the source
    and later pays alone; after ✕ no further pay is auto-assigned.
    **Superseded the same day — the line is chosen, not guessed.** `incomeSourceTargetForTx` no
    longer picks "where earlier pays went, else the largest income line". The user marks one
    template income line with the `$` button (`payTarget: true` on the item in
    `month_template.income`, JSONB, no migration; `payTargetTemplateItem()`); at most one carries
    it, and once one is marked the button is hidden on every other line until it's unmarked
    (`payTargetBtnHtml`). No mark → no auto-assign, and setting the income source says so. A month missing that line
    gets it (crossed off, per item 50). "Use this month as template" carries the mark across by
    name, since it otherwise rebuilds the income list from scratch. Changing the mark doesn't move
    pays already assigned — it only decides where new ones go.
    Payer identity is the Up `description` (the sender's name for incoming payments); the payment's
    wording is `message` and is never compared.

52. **Audit (2026-09-17): paycycle mode does not double-count.** No code change; recorded so it
    needn't be re-derived. Test that decides it: every template/month amount starts at 0, so each
    line's amount must equal the sum of the `txAssignments` filed against that month + item id —
    any transaction counted twice shows up as a line higher than its own transactions. Also check
    each assignment's `monthKey` against `periodKeyFor(date, isIncomeSourcePay(...), starts)`.
    Scenario: pays 27 Jun / 28 Jul / 28 Aug, a merchant-ruled transaction every few days across
    both sides of each payday and month end. Held through: auto-assignment across visiting every
    month; calendar↔paycycle toggled twice (late pays move with the calendar rule, cycle
    boundaries with paycycle); a Sep-cycle transaction re-picked by hand while August was open
    (moved — Sep −16, Aug +16 — never counted in both); exclude then un-exclude; reload.
    A manual pick still files into the month on screen, even if the transaction belongs to another
    cycle — deliberate, it isn't duplication, and the next mode toggle re-files it.
    Harness note: the fake db must survive reload (sessionStorage) or a reload test proves nothing.

53. **Income rows now redraw when a transaction is linked.** Reported as "the paperclip doesn't
    show on the Budget tab until I refresh". `renderGroups()` renders only the category columns —
    the Income section is `renderIncome()`, a separate function — and every transaction path
    (assign modal, create-and-assign, confirm guess, exclude, unlink/fix-total in the panel, saver
    batch, cover toggle, `autoApplyTxRules`, `applyUpDataToAllViews`, re-file) called only
    `renderGroups()`. Category paperclips therefore appeared immediately while a linked pay's never
    did. Each of those sites now calls `renderIncome()` first. If you add a new place that changes
    `txAssignments`, redraw both.

54. **Tech "Last purchased" uses a custom date picker, not `<input type="date">`.** Asked for as
    "smarter, less browsery", plus the native calendar glyph was black in dark mode. The cell is a
    `.pdate-btn` (stroke `CAL_SVG` in `currentColor`, so it follows the theme) opening one shared
    `pdatePanel` (a `.month-actions-panel`, appended to `<body>` for the transformed-pager reason
    in item 4's neighbourhood). Panel: a text box parsed by `parsePurchaseDate` ("today", "3 weeks
    ago", "2 years ago", "mar 2024", "15/3/24" — day-first — "2024", a bare month = its most recent
    past occurrence), quick chips, a year + month grid, then a Monday-first day grid with "don't
    know the day" (uses the 1st). Future dates are disabled everywhere, since it's a purchase date.
    Text box is autofocused on desktop only — on a phone the keyboard would cover the grid.
    `setPurchaseDate` pushes undo, re-renders just that button and updates the progress bar.
    The panel's own click handler calls `stopPropagation` because re-rendering detaches the clicked
    node, which a document-level "clicked outside?" check would otherwise read as outside.
    Recurring costs' "Last charged" is still a native date input.
    **Harness gotcha**: the Browser pane's `computer` key "Return" dispatches `key: ''`; use "Enter".

55. **Tech replacements fund: link a saver, see where its balance should be.** `#techFund` under
    the Tech table. `techFundTarget(monthly)` walks every purchase coming due (repeats included,
    horizon = 2× the longest lifespan, capped at 30 years), treats anything overdue as due today,
    and at each one compares the cumulative cost against the monthly total (`cachedTechMonthlyTotal`)
    × the number of 1sts before it. The worst gap is "Should hold now". With a single item this is
    exactly cost × fraction of lifespan elapsed; with several it also catches a run of close
    purchases. Items without a last-purchased date can't be placed and are listed as not counted.
    Behind → the extra per month that would close the gap by the tightest point.
    The link is `techSaverAccountId` → `user_settings.tech_saver_account_id` (user reported
    running the migration 2026-09-19, not independently verified; before it, it **needed the
    migration**; `saveSettings` drops the column until then, so the link just won't survive a
    reload). The balance is read live from `upSaverAccounts`, never stored.
    **Per-item "Saved" column** (`techSavedAllocation`): with a saver linked, each item is earmarked
    cost × the share of its lifespan already used (so Saved and Next purchase fill together; "both
    full" = buy it), soonest-due covered first if the balance falls short, anything beyond every
    share reported as ahead of schedule and NOT earmarked. **Superseded rule, kept for why:** its balance was
    earmarked against items soonest-due first, each filled to full cost before the next gets
    anything; undated items come last and anything beyond every full cost is reported as left
    over. That filled a headset due 2+ years out almost completely just because it was next in line,
    which the user rightly flagged — an earmark must not run ahead of the item's own clock.
    (Old reasoning: "is this one covered when it's
    due?", and a proportional split shows everything partly funded and nothing buyable.)
    "—" without a linked saver.
    **Monthly transfer override** (`techMonthlyOverride` → `user_settings.tech_monthly_amount`,
    migration reported run by the user 2026-09-19 — previously it
    **needs the migration**): the table's total is now labelled "Suggested"; a figure typed into
    "Monthly transfer" replaces it everywhere — `cachedTechMonthlyTotal`, the template sync and
    the fund maths all carry the effective figure. Clearing the field = null = follow the
    suggestion. The input's value isn't rewritten while it has focus, since `updateTechTotal`
    re-runs on every keystroke.
    The Saved column is a 4-block level meter (`.tech-meter`, lit in quarters; all four ONLY at 100%,
    none only at 0), not a second horizontal bar — picked by the user from mockups after a jar
    and then a capsule (too hard to tell when full) were rejected.

56. **Month close: a checked sweep figure with an append-only record.** Asked for as "at the end of
    each month I want to confidently transfer all the remaining funds", with two named fears — that
    the app misrepresents the budget so the wrong amount goes out, and that editing the month
    afterwards leaves no way to know why that amount went out. Both are answered structurally.
    The figure is never shown alone: `#monthCloseOverlay` shows every term of its derivation plus
    `monthCloseChecks()` — unassigned transactions, unconfirmed guesses, pending (`HELD`) holds,
    items paid but not crossed off, **crossed-off items with no transaction** (the dangerous
    direction: crossing off stops the figure holding that money back, so if it hasn't actually left
    the account a sweep sends it away), items budgeted above their transactions, and where the
    balance came from. Nothing blocks a close — a warning you can't proceed past just teaches you to
    avoid the screen — so the live warnings are stored WITH the close instead.
    `leftOverParts()` was extracted out of `updateSummary` so the Budget tab's headline and the
    close panel read from one computation. Two different numbers for the same thing is exactly what
    makes a sweep figure untrustworthy, and they would otherwise have drifted the first time either
    was touched.
    **The bit worth understanding**: the record stores the month's own `totals`, not just the
    figure, because the figure also moves whenever the balance moves and that is completely normal.
    Comparing totals isolates the only thing worth flagging — the budget being edited after the
    fact. Verified: changing the balance 1612 → 2500 moves the live figure to 2300 and flags
    nothing; crossing an item off flags it and the bar reads "budget edited since — would now be
    $1,412.00". `closeFigureNow()` re-runs the sum with the balance the close was TAKEN on, so the
    edit's effect is shown on its own rather than mixed with every dollar since.
    `monthSweepFigure()` deliberately folds the balance in even when the period isn't current,
    unlike `updateSummary`'s headline: a transfer acts on a real balance whatever month's
    commitments it's netted against. A check says that out loud and `breakdown.balanceCounted`
    carries it into the record.
    Append-only is the whole point — there is deliberately no `updateMonthClose`/`deleteMonthClose`,
    and re-closing inserts a second row (the bar then reads "· 2 closes"). A record you can edit
    afterwards answers nothing.
    **Nothing here moves money**: Up has no transfer endpoint. The splits are the plan you then
    carry out in Up, recorded so it can be checked. `sweepSuggestions()` only pre-fills where the
    app has a defensible number of its own — `techFundTarget()`'s should-hold-now against the linked
    saver's real balance, and each recurring cost's `recurringMonthlyAmount().monthly` (which
    already includes its catch-up). Everything else starts at 0; "rest" fills a row to whatever is
    unallocated.
    `month_closes` **needs the migration** — see Known open items.
    **Two harness traps worth remembering.** `#monthCloseOverlay` had to go with the modals declared
    BEFORE the script block, not the ones after it (`customConfirmOverlay` and friends): those are
    only ever touched from inside functions, but this one's exit button is bound at the top level,
    so declaring it with them made `getElementById` return null and aborted the rest of the script —
    which then surfaced as a confusing `Cannot access 'templateSaveTimer' before initialization`
    from the pagehide handler, i.e. a cascade from the real error rather than a second bug. And the
    harness must not seed an item whose name `tplSourceFor()` owns (Groceries, Tech, Ballet, a
    Monthly Costs row): its amount comes from a source table that is empty in the harness, so it
    gets rewritten to 0 and every figure under test is then about the wrong thing. Also: a merchant
    rule AUTO-assigns, so a ruled transaction can never be the unconfirmed-guess case — seed two
    transactions sharing a description and let the copy-a-past-assignment strategy produce the
    guess.
    **Found by testing, not reading**: the checks reported "All 6 transactions assigned" *and* "4
    guesses unconfirmed" at the same time, because the ok-branch was the `else` of the no-guess pile
    only. A guessed transaction is not an assigned one; it now reports that only when both piles
    are empty.

57. **Fortnightly pay (from 2026-11-25).** The user changed jobs and is paid fortnightly on a
    Wednesday (next business day if that's a holiday; a 14-day cycle from a Wednesday never lands on
    a weekend, so only a Wednesday public holiday shifts it). **Paycycle mode cannot express this**
    and was not made to: `periodKeyForDate` names a cycle `addMonths(cycleStart, 1)`, so two
    fortnights inside one month collapse onto the same period key and `recomputeEffectivePeriod`
    would roll the budget month forward ~26 times a year. Fortnightly periods were also rejected on
    their merits — monthly recurring fees would need re-apportioning and all monthly history would
    stop comparing. **So: calendar mode.**
    The existing `LATE_PAY_DAYS = 7` rule, built for a once-a-month pay near the 28th, happens to
    smooth fortnightly pay rather than break it. Measured over their real schedule: every budget
    month gets exactly 2 pays except **Dec 2026, Jun 2027 and Dec 2027**, which get 3, and **no
    month ever drops to 1**. Their first pay (25 Nov) is inside November's last 7 days, so it files
    to December — November gets nothing from this job, which is correct and still surprising.
    The budgeting decision was floor-vs-smoothing (budget 2 pays and bank the 2 spare a year, vs
    budget 26/12 pays and run a float saver). Item 56 is what resolved it: if every month ends with
    a sweep to zero, a 3-pay month is just a bigger sweep and needs no special rule at all.

58. **The sweep figure holds back money that belongs to a later period.** Found while walking the
    user through their first close, before they ran it — not from a report. Fortnightly pay plus
    `LATE_PAY_DAYS` means a pay landing in the last week of a month funds the month AFTER it, but it
    is in the spending balance from the moment it arrives. So a month-end sweep would have handed
    next month's pay to the savers. Nothing caught it: the pay belongs to the next period, and that
    month's checks only look at that month's transactions. Measured over their Wednesday fortnightly
    cycle it fires at **7 of the next 13 month ends** (Nov 2026, Mar/Apr/May/Sep/Oct/Nov 2027), so it
    is the common case, not an edge.
    `laterPeriodCreditsInBalance()` sums every non-excluded CREDIT whose `periodKeyFor` is after the
    month being closed, and `monthSweepFigure` subtracts it. Any credit counts, not just the income
    source: whatever its origin, it is in the balance and it is not this period's to spend.
    **Deliberately NOT in `leftOverParts()`**, so the Budget tab headline still includes it. Two
    reasons, both worth keeping: the headline answers "how is this period doing", where next
    period's money is not part of the question, and only the sweep figure moves money — but the
    bigger one is cost. `leftOverParts` runs on every render, including per keystroke, while this
    runs only with the panel open, and the walk is over all of `upTransactions` (thousands of rows
    for a daily card user). That is the exact shape of the month-switch and dashboard slowdowns this
    codebase already had to undo once. The two figures therefore differ by exactly the forward-filed
    credits, which is why that gets its own derivation line AND its own check instead of being
    folded in silently.
    Verified: November holds back $4,000 and sweeps $812 from a $5,612 balance; December, whose pay
    it is, holds back nothing. `closeFigureNow` uses the RECORDED laterCredits, not a fresh one, for
    the same reason it uses the recorded balance — every term but the edit has to be held still.
    Also fixed here: the split's "rest" button produced a NEGATIVE amount when the fund suggestions
    already exceeded the figure (Goal −$174.67 got as far as a stored record). Floored at 0, typed
    values clamped too; the tally still reads "over", which is the honest signal to cut another row.
    **Harness traps hit again**: `up_income_source`'s column is `key`, not `merchant_key`, and a
    stub returning the wrong name left `upIncomeSourceKey` null — which silently disables the whole
    late-pay rule, since `periodKeyFor` only shifts when `isPay` is true. Everything looked fine and
    tested nothing. And a fake `/accounts` balance must INCLUDE the seeded transactions: a fixed
    1612 next to a landed 4000 pay is a state that cannot happen, and testing against it produced a
    nonsense −3188.

59. **Close panel, second pass — all five asked for directly.** (a) Renamed to "Close <Month> &
    receipt"; "& sweep" implied the button did the sweeping, which the user read it as. (b) The
    standing disclaimer under the title is gone. (c) The per-saver split editor is gone, replaced by
    two lines — "Set by your template" and "Left over after them" / "Short of them by". The amounts
    were never chosen there: they come from the Tech and Recurring tables and the transfers are
    carried out in Up, so a row per saver was an editor for numbers nobody edits. The per-saver
    figures are still written to the record, which costs nothing and keeps "which saver" answerable.
    `monthCloseSplits`, the `rest` button, the per-row input handler and the tally all went with it.
    (d) A red dot on the button when checks are outstanding, titled with the count. **Computed on a
    300ms debounce and patched in afterwards, never inside `renderMonthCloseBar`**, which runs from
    `updateSummary` on every render while `monthCloseChecks()` walks every loaded transaction and
    every line item — the same hot-path rule as `laterPeriodCreditsInBalance`. Suppressed on a month
    already closed, where the button says "View record" and a dot would point at work the close was
    already taken against. (e) `maybePromptPreviousMonthClose()` offers to open last period's close
    on the first load after a rollover. The "asked" flag is written to localStorage **before** the
    dialog, so declining counts as asked and it can't become a prompt on every load; keyed on userId
    as well, since localStorage is per browser. It runs after `dismissSplash()` — a confirm behind
    the splash is invisible and reads as a hung app — and skips a month that has no data at all.
    **Found by screenshotting, not by reading**: a negative figure rendered as "SAFE TO TRANSFER OUT
    OF SPENDING / -$2,388.00", which reads as though it were safe to transfer negative money. The
    label now switches to "Nothing safe to transfer" and the figure turns `--debit`. The receipt
    line had the same shape ("left over -$174.67") and now says "short by" instead. Generalise: any
    label naming an action is wrong the moment its figure can go negative — check both signs.

60. **Closes start at November 2026.** `CLOSE_HISTORY_START = '2026-11'`, tested by
    `closeInScope(key)`. Months before it predate the feature entirely, so they are not "unclosed" —
    they were never in scope, and offering to close one would invite reconstructing a sweep that
    never happened. Out of scope: the bar renders empty (no button at all), the rollover prompt
    stays quiet, and `scheduleCloseWarnBadge` bails before `monthCloseChecks()` runs. A month that
    somehow HAS a record still shows it rather than hiding it.
    Hardcoded rather than stored, on purpose: one fixed historical fact for this household, and a
    column would be a migration for something that changes never.
    Verified: Sep and Oct render an empty bar, Nov and Dec show the button, an unclosed October
    raises no prompt and writes no flag, and with December current an unclosed November still
    prompts — declining it never asks again, while clearing the flag makes it ask, which proves the
    flag is the actual guard.
    **Testing trap worth remembering**: `await maybePromptPreviousMonthClose()` deadlocks a test,
    because it awaits `customConfirm`, which only settles when something clicks the dialog. Call it
    WITHOUT await, wait for the overlay, then click. Any helper that awaits a confirm has this
    shape.

61. **"How your pay lands across the year" on the Template tab.** Asked for as a simple visual
    breakdown of how income is smoothed. `#incomeSmoothing`, rendered by `renderIncomeSmoothing()`
    from `renderTemplateEditor()` and again from `applyUpDataToAllViews()` (it reads pay dates out
    of `upTransactions`, so it is empty until a load lands).
    **The cadence is learned, never configured** — `payScheduleForYear()` takes the MEDIAN gap
    between `knownPayOccurrences()`, so one holiday-shifted or missed pay can't skew it the way a
    mean would, and there is no setting to get wrong. Known pays are kept and the rest projected
    forward on that interval, then every date goes through `periodKeyFor(..., true, starts)` so the
    chart agrees with where the app actually files each pay (late-pay rule included).
    **Two things that must NOT come from the window**, both found in testing:
    `typical` is the MODE of the per-month counts, not the minimum — the window opens on a month
    already part-way through, so the lowest count is usually an edge artefact (the harness read
    "most months hold 1" off a partial November). And `annualPays` is `365.25 / intervalDays`, not
    the window's total, or a partial first month quietly knocks a whole pay off the annual figure.
    A month with zero pays gets a dashed outline chip, not an empty column that reads as a render
    failure — a real state for them, since their first pay (25 Nov) funds December and November
    gets nothing. It also says so in words.
    It flags a template/reality mismatch: if the template's income total differs from
    `perPay × typical`, it says so in `--debit`, because every month is built from the template and
    that error would be inherited by all of them.
    Fewer than two known pays → a reduced card showing the template's planned monthly and annual
    income plus "once a second one lands, this works out how often you are paid". That is the state
    on 2026-11-24, before their first pay.
    `.smooth-chart` sets `overflow-y:hidden` explicitly beside its `overflow-x:auto` — leaving the
    other axis `visible` is what grew three phantom scroll containers in this app before.
    Verified against a real fortnightly seed: 14-day cadence, 26 pays a year, typical 2, Dec 2026
    and Jun 2027 the 3-pay months, spare $8,000 — which matches the schedule worked out by hand.

62. **Annual income drives the smoothing card.** `user_settings.annual_income` (**needs the
    migration** — see Known open items), `annualIncome` in memory, an input in the card's header.
    A stated salary beats observed pays: one or two of those can be a part-period first pay, a week
    of overtime or a bonus, and the median of two is just their average. Set → `perPay = annual /
    annualPays` and every figure follows from it; blank → fall back to the median observed pay, so
    the card still works before anything is typed. The card says which of the two it used.
    **The header is static markup and only `#incomeSmoothingBody` re-renders.** The input saves on
    a debounce and the panel redraws on every keystroke, so a card that replaced its own innerHTML
    would tear the field out from under the caret. Same reason `renderIncomeSmoothing` only writes
    the input's value when it does not have focus — the Tech monthly-override rule.
    Blank means "work it out from my pays", not zero, which is why the parse maps NaN and <= 0 to
    null rather than 0.
    Verified: observed mode reads $4,000/pay → $104,000; entering 110000 gives $4,230.77 a pay,
    $8,461.54 a usual month and exactly $8,461.54 spare (two pays, as it should be); focus and the
    typed value survive the re-render; clearing returns to observed and stores null; the value
    survives a reload; and with no pays at all it shows the entered annual rather than nothing.

63. **The cadence is stated, not detected — one pay is the whole requirement.** Item 61's learned
    cadence needed TWO pays before the card could say anything, so typing a salary in bought
    nothing until a fortnight had passed. Reported as "I don't want it to need to detect multiple
    pays, just the amount I am entering."
    `pay_cadence_days` (**needs the migration**; 7 / 14 / 28, or 30 meaning the same date each
    calendar month) is a select beside the annual income, defaulting to 14. Null reads as 14, so
    the default is right for this household even before the column exists — the choice just won't
    survive a reload until it does. All gap-median detection is gone.
    One known pay is now the only thing the chart needs, and purely as an ANCHOR for which months
    carry the extra; every amount comes from the stated salary ÷ `PAYS_PER_YEAR(cadence)`. With no
    pay at all the card still gives each pay, the usual month, the year and the template figure,
    and says only the month-by-month part is waiting. Monthly advances by `addMonths` rather than
    by 30 days, or the run drifts a day every February.
    **Two wording bugs the monthly option exposed**, both from assuming the fortnightly case:
    "12 pays a year, which does not divide evenly into 12 months" (it does — now conditional on
    `annualPays % 12`), and "the extra ones are spare" with no extra months (now a separate
    sentence when `extraMonths` is empty). Generalise: a sentence written for the awkward case
    needs re-reading in the tidy one.
    Verified on real figures: a fortnightly salary from a single 25 Nov pay gives 26 pays, the
    right per-pay and usual-month figures, Dec 2026 and Jun 2027 as the 3-pay months and a spare
    of exactly two pays; monthly gives 12 pays, every month 1 and nothing spare; weekly gives 52,
    typical 4, four months of 5.

64. **The smoothing card counts other income too, and its blocks are visible in the dark.** Both
    reported from a screenshot.
    (a) The annual income field covers the JOB only, so every other template income line — a
    parent's contribution, a side income — was missing from the card while `planned` (the template
    total) included it. The mismatch warning was therefore salary against salary-plus-everything-
    else and could not be satisfied. Which line is the job is the one already marked with the `$`
    button (`payTargetTemplateItem()`, item 51), so `otherIncome = planned − payLine.amount` is
    added to the usual month and ×12 to the year. **Nothing is assumed when no line is marked** —
    there is no way to tell the job's line from the rest, so the card keeps to salary-only and says
    to mark it. Note the spare figure is deliberately unchanged by other income: a steady monthly
    amount cannot create a third pay in a month, only the job's cadence can.
    (b) `.smooth-chip` used `--paper-dim`, which in dark mode (#1A1D24) sits two values off the
    card's own `--surface` (#181B22) — the ordinary blocks were all but invisible. New `--chip`
    token (#D7DCE4 / #3B4454) and the month labels moved from `--ink-faint` to `--ink-soft`.
    Measured after: chip rgb(59,68,84) on card rgb(24,27,34).
    **Generalise**: a token picked because it looked right on one surface is a guess about the
    other theme. Check a new colour against the background it will actually sit on, in both.

65. **Smoothing card reworked — "it's all just still confusing".** Items 61–64's PRESENTATION is
    superseded; the maths beneath them is unchanged. The card had accreted one tile and one note
    per question asked of it, which is how it ended up with four abstract figures, a legend and
    five notes. Asked what was actually wrong, the answer was: the strip didn't spell out how much
    goes where, the labels were jargon, and its link to the template was unclear.
    - **The strip carries amounts.** Blocks became bars whose height is proportional to that
      month's income, with the figure printed above each one (`$6,807`, `$9,960`). A bare count of
      blocks made you work out the money yourself, which was the whole complaint.
    - **Plain labels, and only two of them**, both about the year: "Your income for the year" and
      "Extra across the whole year". A normal month and a big month are in the opening sentence,
      so tiles repeating them were half the clutter. The legend went too — the bars are labelled.
    - **The template comparison left the card entirely.** `expectedPayLineAmount()` puts a small
      gold chip showing the right figure directly on the template's pay income row, and one tap
      sets it. Two numbers compared in a distant panel read as two different things rather than
      one disagreeing with itself; on the row it is obviously the same number, and the fix is
      where the number is.
    **Four wording bugs found by reading the rendered output**, all from writing copy for one case
    and not re-reading it in the others: "every a fortnight" (the article was in both the map and
    the sentence); "November brings nothing" printed beside a bar reading $500, because other
    income still lands in a month with no pay; and two yearly figures labelled as though monthly.
    **And a real staleness bug**: the pay-line chip is derived from the annual income, but
    `commitAnnualIncome`/`onPayCadenceChange` only re-rendered the card, so the chip went on
    offering a figure from before the edit ($8,000 against a correct $6,306.69). Both call
    `renderTemplateEditor()` now, which is safe on blur/change because the field being re-rendered
    around is no longer focused.
    `--gold-bg` for the taller bars was wrong in dark mode too — it is DARKER than `--chip` there,
    so the bigger month read as recessed. Solid `--gold` in both themes.

66. **Smoothing, not floor — the budget is levelled and the close holds the reserve back.** The
    card said "extra across the whole year", which the user read against the word smoothing and
    rightly called out: under smoothing there IS no spare. Everything up to item 65 implemented
    the FLOOR model (budget the count that always arrives, bank the surplus). They chose
    smoothing, and specifically rejected a separate float saver — "rather than having a float I
    can just save a little less" — which is the same mechanism stated more simply: the surplus
    from a 3-pay month stays in the account and covers the lean ones, and the monthly sweep to
    savings varies instead of the spending budget.
    `smoothedMonthlyIncome()` = job annual ÷ 12 + other template income, and that is now what the
    card leads with, what `expectedPayLineAmount()` offers for the template's pay line, and what
    the budget is meant to be built on.
    `smoothingReserve()` is the part that makes it work: the worst cumulative shortfall ahead,
    walking forward from the month on screen adding (levelled − what that month brings) and
    keeping the high-water mark. `monthSweepFigure` subtracts it, with its own derivation line and
    a slot on the record. **Without it the close would sweep a 3-pay month's surplus straight out
    and the next five months would be short by exactly the amount meant to even them out** —
    smoothing and a sweep-everything close are otherwise directly contradictory.
    **A 12-month horizon was not enough** and the symptom was subtle: the reserve was correct in
    December ($2,627.79) but read $2,102.23 in June, because from June the window ended before
    the next surplus. `payScheduleForYear` now projects 24 months (`horizon`) and charts the first
    12; the reserve walks the horizon. After: a clean sawtooth, both 3-pay months identical.
    **Known and deliberately not papered over**: Nov 2026 – Oct 2027 contains only 24 pays, not
    26, because the job starts on 25 November. The levelled figure is right from December on; the
    card says in words that November is genuinely light rather than quietly inventing money for
    it.

67. **Close panel: assign the stragglers, and say where the money goes.** Three asks.
    (a) The "not assigned" and "unconfirmed guesses" checks carry an **Assign them** button.
    `startAssignQueue()` loads them into `txAssignQueue` and `closeTxAssignModal()` opens the next
    as each finishes, so a run is one pass instead of hunting the Up tab per transaction. The
    reopen is on a 180ms timer: without it the overlay's own transition reopens mid-fade and the
    search never takes focus.
    (b) `openTxAssignModal` pre-fills the search with the transaction's description and `select()`s
    it. Asked for because the usual reason you land there is that no line fits and the name you
    want is the merchant's. **Known trade-off**: a merchant name matches no item, so the item list
    filters to empty and only the "Create … in" options show. That is the point for creating, and
    the select-all means one keystroke brings the whole list back — verified.
    (c) A **Where it goes** section: what stays in spending (unpaid items + the levelling reserve),
    the template's own set-asides, the month's goal to a chosen saver, and the remainder to another.
    `goal_saver_account_id` / `excess_saver_account_id` (**need the migration**) are picked from
    selects on those two rows. `sweepDestinations()` claims in that order and caps each at what is
    actually left, and says "X short of Y" rather than printing a bare $0.00 against a goal that
    could not be met.
    **The goal is no longer deducted from the sweep figure.** It is money that leaves the spending
    account like everything else; it just has a destination. So it moved from the derivation's
    minus list into the split, and the headline figure rose by it.
    Also: `smoothingReserve()` returns 0 below a dollar — a derivation line reading "−$0.04" is
    noise, not a reserve.

68. **The levelling reserve says what it is reserving FOR.** The user's November close held back
    $2,030.89 where the maths says ~$0 — December brings three pays and more than covers itself,
    so nothing needs holding back. Reproduced from a clean fortnightly anchor and the running
    series never goes positive (`Dec:3=-2628 … May:2=0`, perfectly periodic), so the code is right
    and **their projected schedule is not the one worked out by hand** — almost certainly the
    anchor, since the chart projects forward from the most recent known pay and an old job's pay
    would offset the whole grid. Not diagnosable from here without their data.
    So `smoothingReserveInfo()` now returns the month the high-water mark falls on, and the close
    panel carries a check reading "covers the shortfall each month up to <Month>, and <Month> is
    the next month with an extra pay — if those look wrong, the pay schedule on the Template tab
    is wrong". **A bare reserve figure cannot be sanity-checked; a wrong one looks exactly like a
    right one.** Naming the months makes it checkable by anyone who knows their own payday.
    **Epsilon, not a bare `>`, when tracking the peak**: the high-water mark recurs identically
    each cycle, so float noise picked an arbitrary later occurrence and the check read "up to
    November 2027" beside "June 2027 is the next extra pay" — self-contradictory. `running > worst
    + 0.005` keeps the FIRST peak, which is when the money is actually needed.
    **Resolved the next day, and the anchor theory was right.** Once the first real pay landed
    (25 Nov) the reserve dropped to $0 on its own, because the projection anchors on the most
    recent known pay and that was finally a pay on the real fortnightly grid rather than an old
    job's. No code fix: the schedule is right from here, and the explanatory check above is what
    makes a future offset visible instead of silent.

69. **The sweep figure no longer counts income that has not arrived.** Spotted in a screenshot of
    a real close: balance $4,880.83, income still to come $80.00, not yet crossed off −$105.39,
    "safe to transfer" $4,855.44 — but only $4,775.44 is in the account, so acting on it would
    have **overdrawn by exactly the $80 still expected**. `unreceivedIncome` came along from
    `leftOverParts()`, where it is right: the Budget tab projects how the month will END. This
    figure is money about to leave a real account, and a projection is not a balance.
    Dropped from `monthSweepFigure` and from `closeFigureNow`, and out of the derivation's term
    list; a check says it is being left out and why, rather than it silently vanishing.
    Verified against those exact numbers: the figure is now $4,775.44, which is balance minus what
    stays, and the destinations sum to it to the cent.
    **Generalise**: every term in a figure that moves money has to be cash that exists. Terms
    inherited from a projection need re-justifying one at a time, not carrying over wholesale.

70. **"Assign them" hands the list to the Up tab, and the Budget headline is the misc-saver
    figure.** Both asked for directly.
    (a) The modal queue from item 67 is gone (`txAssignQueue` and `startAssignQueue` deleted).
    `showTheseInUpTab()` sets `upTxOnlyIds`, closes the panel and switches to the Up tab, where
    `visibleUpTransactions()` returns just those — **before** the cover/income/cycle filters,
    since this is an explicit "show me these" and a transaction one of those would hide still
    needs dealing with. A gold banner names the set and counts what is left, recomputed from
    `isTxSettledForClose` so it falls as each is handled rather than claiming the original number
    forever; the rows stay on screen once done, so you can see what you just did. Rationale for
    the change: the Up tab has hold-to-remember, exclude and multi-select, and the modal had none
    of them.
    (b) On the CURRENT period only, `#rtaAmt` shows what will reach the misc saver at close
    (`sweepDestinations(...).excess`) with the label naming that saver. Past and future months
    keep the old "left over" figure — today's balance is not part of their story, the same reason
    the balance bar says "not counted" on one. Falls back to the old behaviour when no excess
    saver is picked.
    **`payScheduleForYear()` had to be memoised first.** That headline redraws on every render
    including per keystroke, and the figure pulls in `smoothingReserve` → `payScheduleForYear`,
    which projects 24 months of pay dates and was being called several times per render. Cached
    on a signature of everything that can change the answer (`upTransactions.length`,
    `cachedPayDates().length`, annual income, cadence, effective month, income source, period
    mode) — verified it still flips 26→12 on a cadence change and tracks an income edit, so the
    cache cannot freeze a stale schedule.

71. **The Template tab's green figure names the misc saver too.** Only the LABEL changed: income −
    costs − goal already IS what would reach that saver in a typical month, because the Tech and
    Recurring lines are themselves template costs. Subtracting `templateTransferTotal()` on top
    would have counted those transfers twice. Falls back to the old wording when no excess saver
    is picked, same as the Budget tab.
    **Latent overlap worth knowing about, not fixed because it does not currently bite.** On the
    BUDGET tab's close panel, an uncrossed Tech or Recurring line sits in "Stays in spending"
    (via `totals.remaining`) while the same obligation is also claimed by "Your template
    transfers" — so the misc figure would be understated by that amount. It does not show up in
    practice because those lines are crossed off once the transfer is made, which is before a
    close. If a close is ever done with them still uncrossed, that is the explanation; the fix is
    to move those items out of "stays in spending" rather than to subtract less.

72. **The pay-line chip was wearing the delete button's clothes.** Reported as "what is that red
    box" — a clipped red pill on the template's income row. `.del-cell button` is (0,1,1) and
    `.tpl-pay-fix` was (0,1,0), so the delete styling won: `width:24px`, `overflow:hidden` (which
    cut "$6,832.25" down to "280."), and the expanding `--debit` disc from its `::before`. An
    "update this figure" control therefore read as a destructive one.
    Fixed the way `.item-menu-toggle` right above it already does — select as
    `.del-cell button.tpl-pay-fix` and kill the `::before`. **This is the third specificity
    collision in this file** (the login button in item 9, `.item-menu-toggle`, now this):
    anything dropped into `.del-cell` that is not a 24px icon button has to out-specify that rule
    deliberately.
    **And a second bug the test caught**: the chip DISPLAYED `expectedPayLineAmount()` (levelled,
    annual ÷ 12) but `matchTemplatePayLine()` still SET `perPay × typical` (the old floor figure).
    They were computed separately and drifted apart when item 66 moved the card to levelling, so
    clicking the chip wrote the wrong number and never cleared its own prompt. Both read from the
    one function now. **Generalise: a control that shows a value and a handler that applies one
    must not compute it twice.**

73. **The close holds back less: no set-aside row, and no reserve for a month that has ended.**
    Both asked for after reading a real receipt, and both are terms being deliberately left out —
    said out loud as checks rather than silently dropped, the same way item 69's unreceived income
    was.
    - **"Your template transfers" is gone from the split.** It was `templateTransferTotal()` — the
      tech fund's should-hold-now gap plus each recurring cost's monthly set-aside — claiming the
      first slice of the figure. Those transfers are adjusted and made by hand in Up, out of what
      the sweep moves, so claiming them here only understated the misc saver. The figure is still
      written to the record (`transfers`) and a check names it. This also retires item 71's latent
      double-claim: with no row, an uncrossed Tech or Recurring line can no longer be counted both
      in "Stays in spending" and in that row.
    - **Uncrossed items are only held back while the period can still spend them.**
      `heldBackRemaining(key, remaining)` returns 0 once `isClosedPeriod(key)`, and
      `monthSweepFigure` (plus `closeFigureNow`, the derivation term, the "Stays in spending" row
      and the record's `staysInSpending`) uses it instead of `totals.remaining`. The close happens
      on the 1st for the month just finished, which is always closed, so in practice nothing is
      reserved — anything still uncrossed was budgeted for a month that is over.
      **Gated on the period rather than removed outright**, because `monthSweepFigure` also feeds
      the Budget tab's current-period headline (item 70): dropping it unconditionally would have
      had mid-month promise the misc saver every dollar of rent not yet charged.
    **Found by testing**: with uncrossed items no longer a term, almost no edit to a finished month
    can move its figure — so the record's "edited since" line was quoting a "would now give"
    identical to the recorded amount, which reads as a contradiction. It now says the figure is
    unaffected, in the ordinary colour, and keeps the quoted figure (and the bar's "Review" button)
    for when one genuinely moved. Verified both branches.

74. **The Up-tab detour comes back on its own, and three checks are gone.**
    (a) "Assign them" sends the outstanding transactions to the Up tab (item 70), and the trip back
    was manual. `showTheseInUpTab` now remembers `upTxOnlyFromCloseMonth` — the month the close was
    being taken for, since the month on screen can be changed while assigning — and
    `returnToMonthClose()` switches back to that month, the Budget tab and the panel, dropping the
    filter on the way (pressing Assign them again rebuilds it from whatever is still outstanding).
    Two routes: a "Back to closing totals" button in the banner, and automatically once the last
    one is settled. The automatic one is on an 800ms timer so the row is seen ticking off rather
    than the tab vanishing under the click, armed once per run via the timer handle (one assignment
    re-renders the list several times), and it checks `#view-up` is still the active view first —
    having navigated away is its own answer about where you want to be. "Show everything" gives up
    the return trip along with the filter, so finishing the work there doesn't yank you anywhere.
    **`activateTab('budget')` silently does nothing** — the Budget tab's `data-view` is `ledger`,
    and `activateTab` returns early when the button isn't found. Caught in the harness.
    (b) Dropped on request: **pending (HELD) transactions**, **items paid but not crossed off** and
    **crossed-off items with no transaction** (plus the paid-but-still-reserved ok-branch). All
    three were about the figure holding the wrong amount back, and item 73 took uncrossed items out
    of the figure for a finished month — so on the only kind of month that gets closed, crossing
    state cannot move the figure and they warned about nothing. "Budgeted above its transactions"
    is deliberately kept: that one is about the budget's own accuracy, not the figure.

75. **The late-pay rule applies to MONTHLY pay only.** `LATE_PAY_DAYS` was written for a salary paid
    once a month near the 28th, where filing it to the month that is ending leaves that month with
    two pays and the next with none. On a fortnightly cadence it buys nothing structurally —
    measured over a real 14-day schedule, both ways give 26 pays a year and two 3-pay months; the
    rule only changes WHICH months those are. What it cost was real: a pay reading as "already
    received for a later period" at every close, and a month you were genuinely paid in showing
    none. `lateNessAppliesToPay()` (`payCadenceDays === 30`) now gates it inside `periodKeyFor`, so
    monthly pay keeps the rule exactly as before.
    Changing the cadence therefore re-files stored pays. `offerRefileMisfiled()` was extracted out
    of the periodMode toggle handler — the same confirm, toast and `refileAssignmentsToCurrentMode`
    call — and `onPayCadenceChange` now awaits it. `offerLatePayRuleRefileOnce()` offers the same
    thing once per user on load (`latePayRuleScoped` in localStorage, keyed on `authUserId`), for
    pays already filed under the old rule before this shipped; it writes the flag BEFORE the
    dialog, so declining counts as asked.
    Verified in the harness: a 25 Nov pay files to 2026-11 on fortnightly with `laterPeriodCredits`
    0, still files to 2026-12 on monthly with $4,000 of later credits, spending on the 29th stays
    in November either way, the 3-pay months move to Mar/Sep 2027, and a pay stored under the old
    rule's answer is detected as misfiled 2026-12 → 2026-11.

76. **Tick off a goal you already transferred by hand.** Asked for directly: the user moves the
    month's savings goal to its saver during the month, not at the close, so the close was claiming
    it a second time. The figure itself was always right — it is derived from the balance, and a
    goal already moved is already out of the balance. What was wrong was the SPLIT:
    `sweepDestinations` took the goal off the top, so the misc saver was understated by exactly the
    goal and the panel asked for a transfer that had already happened.
    `monthData.goalTransferred` → `months.goal_transferred` (column verified live 2026-11-28, see
    Known open items). The goal row keeps its figure (struck through, as a record and as somewhere to
    untick) but claims nothing, so everything flows to the misc saver. The Budget tab's headline
    follows for free, being `sweepDestinations(...).excess` already.
    **Its own narrow upsert**, `db.saveMonthGoalTransferred`, for the same reason as
    `saveMonthIncomeEmoji`: bundled into the routine `saveMonth` an unmigrated column would reject
    the whole row — every amount and name — rather than just this flag. That also means
    `saveCurrentMonth()` does NOT write it, so `undo()` calls `saveGoalTransferred()` when it
    restores a snapshot; without that the flag reverts in memory, stays set in the database, and
    the two only disagree visibly on the next reload.
    `commitMonthClose` records `breakdown.goalAlreadyTransferred`, and `destinations` stores each
    row's `claimed` rather than its `amount` — the receipt is a list of what MOVES, and nothing
    moves to a goal already sent. A check says it out loud, the same way items 69 and 73 announce
    terms deliberately left out.
    **The tick lives on the Budget tab's green card, not in the close panel** (moved 2026-11-28 on
    request): `#goalSentBtn` in `.goal-row`, rendered by `updateSummary` so it appears only with a
    goal set and carries the state. That is where the goal is read day to day, so it is where you
    notice you have already moved it; the close panel still shows the resulting state (struck-through
    figure, "Already transferred — marked on the Budget tab") but is no longer the control. The pill
    is styled against the card's own white ink, and its `on` colour is a neutral dark rather than the
    green card's ink because that card also goes red (over) and grey (zero) — checked in all three.
    **Found by screenshotting, none of it visible in the code.** While the tick was still in the
    panel it was a fourth item on `.mc-dest`'s flex line, which left the caption a ~110px column and
    broke it into six lines (a 119px row). `.mc-dest` is now two lines — name/picker/figure, then
    the caption full width — which shrank every row and improved the two that were already there;
    that stayed after the tick moved. The "Stays in spending" row is built by its own markup, not
    the `dests.map`, so it had to be restructured too or its figure dropped to a line of its own.
    And the panel tick first used `--paper-dim`, **the item-64 trap again** — in dark mode that sits
    two values off the panel's surface, so it was invisible but for its border. That rule went with
    the tick, but the trap is worth remembering for the next small control. Verified at 1280 and at
    375, in both themes.

77. **"Monthly costs are not saving when I update totals" — two causes, both in the same path.**
    (a) **`monthly_costs.round_to` has never existed in the live database**, though schema.sql has
    declared it since 2026-07-27. `saveMonthlyCosts` is DELETE-all then INSERT-all, so the delete
    succeeded and the insert was rejected `PGRST204`, swallowed by `saveMonthlyCosts`'s empty catch:
    **every edit emptied the table**, and the next load fell through to `loadEverything`'s default
    single "Public Transport $20" row. Found by the REST probe, not by reading — and found only
    because the whole schema was swept rather than the column anyone suspected.
    The retry that `saveTechItems` already had for exactly this (item 50) is now
    `insertDroppingUnknownColumns(table, rows)`, used by both: it drops the column PostgREST names
    and re-inserts, so the rows survive and only the unmigrated field is lost. The repair SQL is
    `supabase/repair-monthly-costs-round-to.sql`, run by the user and verified applied 2026-11-30.
    (b) **The per-keystroke saves raced each other**, and this one survives the migration.
    These tables are saved on every `input` event with nothing serialising them, so two saves
    overlap: both DELETE before either INSERTs, and the later insert then fails on duplicate ids —
    leaving the table holding the EARLIER keystroke's value. Reproduced in the harness: typing
    "120" left **12** on the server. There is also a window in between where the table is empty, so
    a refresh there loses everything (the item-30 shape again, in a different table).
    `queueTableSave(table, run)` chains each table's saves and lets a save queued behind an
    in-flight one replace any other waiting one — safe because the callback reads live state, so
    the last write always sends what is on screen and intermediate keystrokes cost nothing. Applied
    to all five record tables, since they share the shape exactly; typing "120" now issues two
    writes, strictly serial, and lands 120.
    **Generalise**: a swallowed error plus delete-then-insert is silent data loss, not a failed
    save — and "it didn't save" is worth testing with a fake db that has real latency, because a
    synchronous in-memory one cannot show either of these.

78. **The close keeps back a runway to the next pay.** Asked for directly: "I want the close figure
    to leave enough in there to make it to the next pay with a few hundred dollars at least to
    spare". Nothing did. Measured over the real fortnightly schedule, the close is on the 1st and a
    month's first pay falls anywhere from the 1st to the 14th — **Apr 2027 is 14 days, Oct 2027 is
    13** — so sweeping the balance flat left up to a fortnight with nothing coming in. The levelling
    reserve (item 66) does not cover it: that is income timing ACROSS months and is $0 in most of
    them. The two other terms were confirmed by the user as deliberately doing nothing here —
    uncrossed items are already zeroed on a closed period (item 73), and `laterCredits` is
    structurally $0 on a fortnightly cadence since the late-pay rule only fires for monthly pay
    (item 75).
    `spendRunwayInfo()` = (coming month's budget ÷ its days) × days to its first pay, + `SPEND_CUSHION`
    ($300, hardcoded for the CLOSE_HISTORY_START reason: one number for this household). The rate is
    budget-derived by the user's choice over observed spending. `payScheduleForYear()` now also
    returns `dates`, because this is a question about WHEN cash arrives, not which period it funds.
    **The pay day itself counts** among the days to cover, and both ends are snapped to local
    midnight before subtracting — a projected pay carries the time of day of the pay it was
    projected from, so a raw difference is a fraction of a day out and rounds up to a spurious extra
    day (it read 10 days to 9 December instead of 9).
    **`autoTransfer` on a template item is the other half, and it is not optional.** The user's
    savers are fed by standing orders that move the month's amounts out on the 1st, so those lines
    are NOT spent from the spending account over the month and counting them in the daily rate
    reserves the same money twice. Marked with the `↗` button on the Template tab, stored on the
    template item (JSONB, no migration, same as `overflowTo`). Verified: $5,700 of template cost
    with $1,500 marked drops a 9-day runway from $1,654.84 to $1,219.35.
    Confirmed by the user that the standing orders have already fired by the time they close, so
    there is deliberately **no transfer term** in the figure — the balance being closed against is
    already net of them.
    The check names the day count, the date, the daily rate and the excluded total, for the reason
    item 68 gives: a bare held-back figure cannot be sanity-checked, and a wrong one looks exactly
    like a right one. No known pay ahead is a **warn**, not a silent $0.
    **A third button did not fit the row, and the fix is where the width came from.** `.lrow.leaf`
    gives the last column 66px, enough for two 24px buttons; the delete was silently squeezed to
    12px. Widening that column took the space from the name and "Holiday fund" stopped fitting
    (measured, not guessed — `scrollWidth > clientWidth`). The width comes out of the AMOUNT column
    instead, which holds short numbers: `.template-cats` rows and their category header both go to
    `1fr 92px 84px`. **Move the header with the rows** or the amount column stops lining up. Note
    the 8px offset between a header's `.gcell` and a row's is PRE-EXISTING — measured before and
    after, identical — so don't go chasing it.

79. **A month is "done" when it is CLOSED, not when the calendar passes it.** Asked for as "the
    whole active balance only showing for the current month should only take effect after I have
    closed off all finished months". Before this, the balance stopped counting the moment
    `todaysEffectiveMonthKey` moved on — so on the 1st, the November you were still settling went
    inert (headline fell back to "left over", balance bar said "not counted", and on mobile the bar
    hid itself) at exactly the moment you opened it to close it.
    `balanceCountsFor(key)` = `isCurrentPeriod(key) || awaitingClose(key)`, and `awaitingClose` is
    in scope + a closed period + has data + no close record. Three call sites: `leftOverParts`'s
    `applyBalanceToTotal`, the `current-period` class on the bar, and the bar's caption. The
    headline and the misc-saver label ride on `applyBalanceToTotal` already, so they follow for
    free. **Once every finished month has a record this is byte-for-byte the old rule**, which is
    what makes it safe — it only ever relaxes while something is outstanding.
    Two guards worth keeping: `existingMonths.includes(key)` (a month nobody entered anything into
    has nothing to close — the same test `maybePromptPreviousMonthClose` uses), and
    `monthClosesAvailable`, because with no `month_closes` table nothing can ever read as closed
    and every month in scope would qualify forever.
    The caption now gives the REASON — "this month is closed" vs "viewing a different period" —
    since with two different rules in play an unclosed November counting the balance while a closed
    one doesn't otherwise looks arbitrary.
    `heldBackRemaining` deliberately still keys on `isClosedPeriod`, not on this: an item not
    crossed off by the 1st will not now be paid out of that month's budget, which is a fact about
    the calendar rather than about whether the close has been recorded.
    Verified on 2026-12-01 with Oct/Nov/Dec seeded: December counts, November counts while
    unclosed, October (before `CLOSE_HISTORY_START`) does not, and closing November flips it to
    "Not counted — this month is closed" with the headline reverting to the plain left-over figure.

80. **Two devices now agree: the stash only carries pending work, and a returning tab re-reads.**
    Reported as "I uncrossed everything on the app and that wasn't reflected on the browser on my
    desktop… desktop and phone don't always line up". Audited rather than guessed at, and there
    were two separate causes, both proven in the harness.
    (a) **`loadEverything()` runs exactly once, at init.** Nothing else ever re-reads the database
    — only `refreshUpSpendingBalance()` repeats, and that is the bank balance alone. A desktop tab
    left open showed whatever was true when it was opened, and the first edit made there wrote its
    whole stale month back over the phone's work, because `months` and `month_template` are
    whole-row JSONB upserts.
    (b) **The stash was a stale-write machine.** `stashUnsavedState()` wrote a blanket copy of
    `monthData` + `monthTemplate` + `txAssignments` on EVERY visibilitychange→hidden, whether or
    not anything was unsaved, and `replayStashedSave()` then wrote it to the server before the
    next load. So **nothing had to be edited on the desktop for it to clobber the phone** — merely
    backgrounding the tab and reopening it was enough. Proven with a control: forcing the old
    unconditional stash put `Food:CROSSED` back over the phone's uncross; with the gate it
    survived.
    `monthDirty` / `templateDirty` / `txDirty` are set when a write is scheduled or starts and
    cleared only when one lands. The stash now writes **only the dirty parts, omitting the others
    entirely** rather than nulling them — `replayStashedSave` tests truthiness, and `{}` would
    still replay. No stash at all is written when nothing is pending.
    `clearSaveStashIfClean()` replaces the bare `clearSaveStash()` on every success path: the
    month and the assignments are protected together, so clearing when one half lands would drop
    the net while the other is still in flight or has failed. That also means `saveTxAssignments`
    can clear it now, which it deliberately could not before.
    `refreshFromServerOnReturn()` is (a)'s half: flush pending saves **awaited first** (the read
    replaces all three wholesale, so anything inside its 500ms debounce would be discarded rather
    than merged), then `loadEverything()`, then re-render. Three guards, each for a real failure:
    `appReady` (set at the very end of init, after the two confirm dialogs — a reload underneath
    one of those), a **15s minimum hidden time** (a two-second alt-tab cannot have picked up
    someone else's edit, and the re-render would throw the caret out of whatever was being typed),
    and `.modal-overlay.show` (a decision half made must not have its numbers changed underneath
    it). Also on `pageshow` with `persisted`, since a bfcache restore — the usual way a
    backgrounded phone browser comes back — does not reliably fire visibilitychange.
    **`settings.currentMonth` must be restored after the load**: it is the OTHER device's view,
    so without that, coming back to the tab drags this one to whatever month the phone last had
    open. Verified it stays on December while the phone sits on November.
    **Not fixed, and known**: this is refresh-on-return, not live sync — two tabs open side by
    side still diverge until one is backgrounded. And `finishLoadMonth()` ends with
    `scheduleSave()`, so a month load marks it dirty for ~500ms; harmless, since what it would
    stash in that window is exactly what it just read.
    Write-granularity map from the audit, worth keeping: **whole-row or delete-all+insert-all
    (so a stale writer overwrites everything)** — `months`, `month_template`, `tech_items`,
    `grocery*`, `mtg_rows`, `monthly_costs`, `recurring_costs`, `tx_rules`, `up_transfer_rules`,
    `price_change_notes`. **Per-row or partial (a stale writer only loses its own field)** —
    `tx_assignments`, `user_settings`, `month_closes`, `up_income_source`.

81. **Close panel: cross off on open, icons per check, and file a transaction into another month.**
    Four asks, plus two real bugs the testing turned up.
    (a) **Opening the panel offers to cross off every outstanding COST.** Income is deliberately
    left alone — an income line is crossed when the pay lands, a different fact about a different
    thing. Asked once per month per session (`closeCrossOffAsked`), because `returnToMonthClose()`
    reopens the panel after every trip to the Up tab and a prompt on each of those is a nag.
    Fires after `.show`, so the question arrives over a panel already on screen. Pushes undo.
    (b) **Per-check icons** (`MC_IC`, stroke SVG in `currentColor`): ledger for "all N
    transactions assigned", calendar for "not the current period", an out-tray arrow for "goal
    already transferred", a padlock for both kept-back lines, a clock for "income not arrived
    yet". `.mc-check-ic.glyph` drops the 16px filled disc — a 15px drawing inside it is a smudge.
    The checks that are there EVERY month are the ones that get a picture; the occasional ones
    keep the ✓/! so an unusual row still stands out.
    The explanation text is gone from period / goal-transferred / income-not-arrived (asked for:
    once you know what the line means, a paragraph restating it is noise), and the two kept-back
    details are now itemised fragments rather than prose — `9 days to 9 Dec · $23.23 a day ·
    $300.00 spare`, `covers each month to February 2027 · next extra pay March 2027`.
    (c) **A transaction can be filed into another month.** `#txAssignMonthLbl` became
    `#txAssignMonthPick`, listing every existing month plus the one either side of the one on
    screen (`assignableMonthKeys`), so a late arrival can go forward into a period not started
    yet. It has **two meanings on purpose**: on a transaction already attributed, changing the
    month IS the action — move and close, one click; on one not yet assigned there is nothing to
    move, so the choice waits and applies when a line is picked. Either way the assignment is
    made in the month on screen and then MOVED, via `moveTxsToMonth` →
    `refileAssignmentsToCurrentMode(..., {createMissing:true})`, which already knows how to take
    the amount off one month's line, add it to the other's, create a missing line or month from
    the template, and save both. A month picked by hand beats `refileLatePayIfNeeded` — that rule
    is a guess about where a pay belongs and this is someone saying where it belongs. A bulk
    selection moves with it (read before `applyBulkAssignIfSelected` clears the selection).
    Verified: Nov → Dec moved $150 off November's line and onto December's, an unassigned one
    stayed open until a line was picked, and a pay moved into a non-existent October built it
    from the template with the pay already in it.
    (d) **`smoothingReserveInfo()` returned 0 for any month that had already ended.** The horizon
    starts at `todaysEffectiveMonthKey`, so `months.findIndex(key)` never found a finished month
    and the function bailed — meaning the levelling reserve was **silently $0 at exactly the
    moment it is used, on the 1st, closing the month just gone**. Measured on a real fortnightly
    seed: $0 where it should be $2,000.01. It now walks the whole horizon when the month on
    screen is before it, which asks the same question (what do the months after this one need);
    a month past the END of the horizon still returns 0, since it genuinely has nothing ahead.
    (e) **The epsilon in that peak-finder was a hundred times too small.** The levelled figure is
    rounded to cents, so twelve of it do not add up to the annual income exactly and the running
    total creeps ~4c a year. Over a 24-month horizon that beat the `+0.005` tolerance, so each
    later recurrence of the same peak displaced the first and the check read "covers each month
    to February 2028" beside "next extra pay March 2027" — self-contradictory, which is the exact
    failure item 68 added the epsilon to prevent. Now `+1`: sub-dollar differences cannot matter,
    the reserve is floored at a dollar anyway.
    **Testing trap, seen again (item 58's):** `up_income_source.key` must be what
    `extractMerchantKey` produces (`acme__in`), not the bare payer (`acme`). Seeded wrong,
    `isIncomeSourceTx` is false for every transaction, so no pay dates are known, the schedule is
    empty and runway, reserve and the late-pay rule all silently do nothing while the app looks
    perfectly healthy.

82. **Close panel restyled, and the ordinary close stopped reading as a fault.**
    - **Tick left, subject icon right.** The per-check icons from item 81 moved to a neutral
      `.mc-check-tile` (26px rounded, `--chip` ground, `--ink-soft` stroke) on the far side of the
      row, and the ✓/! disc is back on the left for every check. The reason is division of
      labour: the tick carries the VERDICT, so a coloured subject icon sitting beside it competed
      for that job and a row read as having two marks about the same thing.
    - **Detail fragments are chips.** A check can now carry `bits: []` instead of prose `detail`
      (`.mc-chips`/`.mc-chip`), which is what the runway and reserve lines wanted all along — they
      were already ` · `-joined fragments pretending to be a sentence. "Budgeted above its
      transactions" uses it for the item names, capped at 6 plus a `+N more` chip.
    - **The figure block reads as a sum.** Its label is a pill (gold, or `--debit` when the figure
      is negative), and each derivation term is its own bordered tile carrying the SAME icon as
      the check that explains it, so the two halves of the panel are visibly one thing.
      `.mc-term` is `--surface` **with a border**, not a bare fill: in dark mode `--surface`
      (#181B22) sits two values off the figure block's `--paper-dim` (#1A1D24) and the tile would
      otherwise be invisible — the item-64 trap, now avoided by design rather than discovered
      again. Measured in dark: tile rgb(24,27,34) on rgb(26,29,36), edge rgb(42,46,56).
    - **"<Month> is not the current period" is no longer a warning when it is the month just
      gone.** The user closes on the 1st of the following month, every time, so the one case the
      screen exists for was contributing to "Record with N warnings" and to the red dot. Keyed on
      `settings.currentMonth === addMonths(todaysEffectiveMonthKey, -1)` → `ok` and reworded to
      "Closing November 2026, the month just gone"; **any other** non-current month still warns,
      because reaching back several months or closing one that hasn't finished is not routine.
      Verified both branches off the same seed.
    Verified at 1280 and 375 in both themes: no horizontal overflow, chips wrap, tiles hold the
    right edge.
    - **The icons are blue, not grey** (asked for straight after). `.mc-check-tile` is
      `--gold-bg`/`--gold` and `.mc-term-ic` is `--gold`, the same pair the figure label's pill
      already uses, so the panel reads as one blue system rather than a grey chrome layer.
      The detail chips stay `--chip`/`--ink-soft` — they are text, not icons, and colouring them
      too would leave nothing quiet on the row. The subject icon is deliberately NOT a level
      colour: it says what the row is about, never whether the row is good or bad, which is the
      tick's job. Measured on the row's own ground in both themes — light rgb(234,240,254) behind
      rgb(59,111,224), dark rgb(30,42,70) behind rgb(111,147,232).

83. **Close panel, third pass — a one-line split, and the whole panel centred.** Item 82's checks
    are unchanged; this is "Where it goes" plus alignment.
    **A rejected experiment first, kept because the reasoning is worth having.** Asked to see the
    checks with centred text, no icons and a green/red tinted card each, it was built, shown and
    then reverted on request (`287d91e` → reverted in this commit; the before/after is in git if it
    ever comes up again). What it looked like: each check its own `--credit-bg` / `--debit-bg` card
    with a same-hue border, the ✓/! disc and subject tiles gone. Two things that were right about
    it and would apply to any retry — tinted rows must be SEPARATE cards, because in one bordered
    box a green and a red block run together and read as a striped surface rather than two
    verdicts; and chips on a tint have to go `--chip` → `--surface`, since grey on a tint goes
    muddy. Two things that were wrong: with five of seven checks green it reads as a wall of colour
    where the exceptions used to stand out, and green already means "under budget" elsewhere in
    this app. **The ask was to SEE it, not to ship it** — "let me see what it might look like"
    bought a screenshot, and the follow-up asks ("get rid of the reminder text", "center everything
    else") were about the same screen, not approval of the experiment under it. Build those into
    the working tree, screenshot, and wait to be told.
    - **"Where it goes" lost its captions.** "Everyday spending until your next pay", "This
      month's goal" and "Everything else" were reminders of things the panel says elsewhere. The
      only one kept is the goal's shortfall — a bare $0.00 against a goal of $1,000 reads as a
      broken figure, and nothing else carries that fact, where "already transferred" has both the
      struck-through figure and a check of its own.
    - **`role` vs `name` on a destination.** With the captions gone, two rows each showed a saver
      name, a picker and a figure with nothing saying which was the goal — and the saver name was
      printed TWICE per row, once as the label and again inside its own picker. `role` ("Goal",
      "Leftover") is what the panel shows; `name` stays the saver and is what the record keeps, so
      the receipt still reads "Sent: House $1,000.00 · Misc $1,490.96". Verified against a stored
      record, not assumed.
    - **One line per row.** `.mc-dest-name` truncates rather than wrapping. **Why the labels are
      two words, not sentences**: at 375 the row has ~313px for label + 130px picker + figure, so
      "This month's goal" clipped to "This mont…" however the flex was tuned. Letting the picker
      shrink first (`flex:0 1 130px; min-width:0` with the name on a content basis) recovered
      ~30px and still wasn't enough — measured, `scrollWidth 108` into `clientWidth 78`. Short
      labels fit with room spare and the picker beside them names the saver anyway.
      **Generalise**: when three things plus a select will not fit a phone row, shorten the text
      rather than re-tuning the flex — the flex was never the thing that was wrong.
    - **Everything on the panel is centred** (asked for right after): the title, the figure block,
      the derivation terms, the destination rows, the notes, the Record button and the stored
      record's lines. A row's contents are centred as a GROUP (`justify-content:center` with the
      cells at `flex:0 1 auto`) rather than each cell pinned to an edge of a full-width row — the
      side effect is that the amounts no longer line up in a column, which is inherent to centring
      and was the explicit ask.
      `#monthCloseTitle`, not `.tx-assign-hdr`: that class is shared with the assign-transaction
      modal, which is not centred.
    - **`.mc-sec-lbl` is a heading now**, centred, 1rem, `--ink`, weight 800, with `22px 0 11px` of
      margin. At .72rem uppercase `--ink-soft` it read as a label belonging to the row beneath it
      rather than as the name of a section.
      The checks themselves are the one thing left-aligned, which is a consequence of the revert
      above rather than a choice: their rows carry a tick on one edge and an icon tile on the other,
      so there is nothing to centre.
    - **The destination columns line up** (reported from a screenshot: the two pickers started at a
      different x and the amounts with them, because a centred flex row is only as wide as its own
      contents and "Goal" is shorter than "Leftover"). `.mc-dest-top` is a grid of **fixed** tracks
      — `52px 104px 92px`, gap 6 — centred as a block. Fixed is the point: each row is its own grid,
      so an `auto`/`max-content` track or an `fr` sharing free space resolves per row and the
      columns drift again; only fixed widths align them without putting every row in one shared
      grid (or subgrid, whose track lines ignore the row's own padding). The label is right-aligned
      into its track so it butts against the picker, and the labels are deliberately NOT aligned
      with each other — that was the explicit ask.
      `.no-pick` on the "Stays in spending" row spans its name across tracks 1–2, since 52px would
      clip it and its figure still has to sit in the savers' column.
      **The widths are measured, not chosen.** The panel is ~360px wide at EVERY size — the box is
      a percentage of the pager, not of the window, so its `max-width:560px` is never reached —
      leaving the row 262px at 375 and 274px on a desktop pane. Measured at the row's own font:
      "Leftover" 50, "Stays in spending" 108, "$2,509.04" 82, "$12,345.67" 92. A first cut at
      `70 126 84` overflowed 262 by 34px and `.mc-list`'s `overflow:hidden` **silently cut the end
      off the amount** — the figure read "$2,509.0" with no other sign anything was wrong.
      **Generalise**: a fixed-track grid inside an `overflow:hidden` box fails by truncating
      content rather than by scrolling, so measure the container before picking the numbers.

84. **The pay schedule falls back to the marked pay line when the income source goes quiet.**
    Reported as a warning on the November close: "nothing kept back to reach your next pay because
    it can't tell when I should get paid next". Cause: every pay date in this app comes from
    `knownPayOccurrences()`, which is `getIncomeSourceOccurrences()` (gated on `upIncomeSourceKey`
    AND `isIncomeSourceTx`, i.e. `payerName(desc) === upIncomeSourceLabel`) plus the localStorage
    cache, which is keyed on that same label. **Change jobs and all of it goes to nothing at once**
    — the new payer (ANZ) doesn't match the saved label, and the cache invalidates itself on the
    label too. With no anchor `computePayScheduleForYear` returns no `dates` at all, so
    `spendRunwayInfo()` finds no next pay, item 78's runway is $0 and item 66's levelling reserve
    is $0 with it.
    `payAnchorFromPayLine()` is the fallback: the most recent non-excluded transaction attributed
    to the template's `$`-marked pay line. **Read out of `txAssignments`, not `upTransactions`**,
    because `item_name` IS a column on `tx_assignments` — so it survives a reload and spans every
    month, where a month's item id does not and the loaded timeframe may hold no pay at all.
    Direction isn't checked: `txAmt` is stored absolute, and an assignment to an income line is a
    credit by construction. **Nothing is assumed without the `$` mark** — there is no way to tell
    the job's line from a parent's contribution, the same rule `incomeSourceTargetForTx` follows
    (item 51) — so with no mark the warn still fires, and its text now says to set one.
    Used **only when the income source has nothing to offer**, so a working link stays
    authoritative. The cadence half of the ask needed no work: one anchor is the whole requirement
    since item 63, and `payCadenceDays` projects the rest. The check carries a `dates from your
    marked pay line` chip when the fallback is in play, for item 68's reason — a figure built on
    the wrong pay schedule looks exactly like one built on the right one.
    **The memo had to learn a new input.** `payScheduleForYear()`'s signature (item 70) had nothing
    in it that moves when an assignment changes, and walking `txAssignments` per call is the hot-
    path cost that memo exists to avoid — it holds a row per transaction and the signature is
    computed on every render. Hence `txAssignmentsVersion` / `markTxAssignmentsChanged()`.
    **Bumping it in `saveTxAssignments()` alone is NOT enough, and this was measured rather than
    assumed**: the Up tab's exclude handler runs `scheduleSave(); renderIncome(); renderGroups();
    updateSummary(); saveTxAssignments();` — the renders come BEFORE the save, so that render reads
    a schedule built on the old anchor. It is also bumped in `excludeTx` and `assignTxToItem`, the
    only two helpers that change what a transaction is attributed to. Verified: `excludeTx('t4')`
    with no save and no await flips `enough` true→false immediately.
    Verified in the harness against a stale source (`oldco__in` saved, the pay landing as `ANZ`):
    closing November went from the warn to "$509.03 kept back · 9 days to 9 Dec · $23.23 a day",
    the reserve came back at $2,000.01, and the Template tab's chart filled in (Mar/Sep 2027 the
    3-pay months off a 25 Nov anchor). Controls: unmark the pay line → warn; mark it but exclude
    the only assignment → warn; point the source at ANZ → same answer with
    `anchorFromPayLine:false`, i.e. the link still wins.

85. **A failed close now says what failed, and the toast is no longer behind the panel.** Reported
    as "Could not record the close — nothing was saved" on the real November close. The cause could
    not be named from here, and that was the actual defect: `commitMonthClose`'s catch threw the
    error into `console.warn` and showed one fixed sentence, so the one thing worth knowing never
    reached the person who had to act on it.
    **What was ruled out, by probe rather than by reading.** All 11 columns the insert sends
    (`id, user_id, month_key, closed_at, amount, breakdown, totals, snapshot, warnings, splits,
    note`) answer `200 []` to the anonymous REST select, with `zzq_invented_control` correctly
    failing `400 42703` — so no missing column. An anonymous `POST {}` is rejected `42501` exactly
    like `months` and `tx_assignments`, so the owner policy is on and correct. `rec` is built
    before the "Recording…" toast, so a throw in `monthCloseSnapshot`/`sweepDestinations` could not
    have produced this message, and every value in it is plain JSON. The remaining candidate the
    code could not distinguish — and the one that fits a long-open tab — is an **expired session**:
    supabase-js falls back to the publishable key, every write becomes anonymous and is refused
    `42501`/401, while the app keeps working off state `loadEverything()` read once at init
    (item 80). Nothing re-reads, so there is no second symptom.
    `describeDbError(err, table)` turns a rejected write into `{short, detail, code, sql}`:
    PGRST204/42703 → the column name plus a runnable `alter table … add column if not exists`
    (types come from `MONTH_CLOSE_COL_SQL`, the table's own declaration — generic "run the
    migration" advice is useless when you are already at the SQL Editor), 42P01/PGRST205 → the
    table, 42501/401/403 → sign in again, 23502 → the column that came out empty, a bare fetch
    failure → the connection. `monthCloseError` keeps it on the panel (`.mc-err`, with the SQL in
    a `user-select:all` block) because a toast is gone long before you have finished reading it,
    and clears on the next successful close.
    **The toast was `z-index:100` under `.modal-overlay`'s 200**, which is why it rendered as a
    grey bar through the overlay's own scrim at the foot of the screen — it was never a styling
    accident, the toast was literally behind the panel. Now 1100 (above the auth overlay's 1000
    too, below `#appSplash`'s 9999), with `{error:true}` → `.toast.err`: `--debit` ground,
    **`--paper` ink** (fixed white is unreadable on dark mode's `#F0707A`), a ⚠ glyph, 11s rather
    than 2.4s, and click-to-dismiss.
    **`.toast.err` needs an explicit `width`, not `max-width`.** `.toast` is `left:50%` with no
    `right`, so its shrink-to-fit containing block is only half the viewport — at 375 a long
    message wrapped into a 188px column down the right-hand side. Invisible for the short toasts
    this app had until now. Measured after: 343px of 375, no page overflow.
    Verified in the harness (fake db with real latency, rejecting the insert with PostgREST-shaped
    errors) across PGRST204 / 42501 / 42P01 / 23502 / network / unknown, in both themes at 1280 and
    375, plus a successful retry clearing the panel error and recording the close.

86. **Nothing noticed the session dying, and now a write refreshes it.** The follow-up to 85's
    leading theory. `waitForAuth()` runs once at init and **unsubscribes its listener the moment
    it resolves**, so after that point the app has no auth listener at all: `authUserId` stays
    set, the sign-in box never comes back, and because nothing re-reads after init (item 80) a
    dead session looks exactly like a healthy one while every write is refused `42501`.
    `writeWithSession(run)` is the whole mechanism: run the write, and **only if it is refused on
    auth**, refresh the session once and run it again; if the refresh fails too, `noteAuthLost()`.
    Used by `commitMonthClose` and `saveCurrentMonth`.
    **The retry has to come first, before declaring anything.** The first version refreshed
    *before* each write and had `saveCurrentMonth` call `noteAuthLost()` straight from its catch.
    Testing killed it: a month save put the sign-in box up over a session that was fine — the very
    next write refreshed it and succeeded a second later. A stale token is the common case and a
    recoverable one, so being signed out is what is left when a refresh has actually failed, not
    what you say on a 42501.
    Retrying is safe **because** an auth refusal means nothing was written — which matters most
    for the close, whose insert is append-only and would otherwise risk two records of one close.
    Verified: refused once then fine → 2 attempts, exactly 1 record. A non-auth error (PGRST204)
    is not retried at all.
    `ensureFreshSession()` returns early when `expires_at` is more than `SESSION_MARGIN_MS` (60s)
    away, so it costs one local read; and since `writeWithSession` only reaches it after a
    refusal, **a healthy close makes zero extra auth calls** — measured, not assumed.
    `noteAuthLost()` fires once (`authLost`), says so in an error toast and calls
    `showAuthOverlay()`. **The reload listener it registers is not optional**: `hideAuthOverlay`
    is only ever called from `waitForAuth`, which unsubscribed long ago, so without it signing in
    at that box leaves the box up forever. Pending work survives the reload — pagehide stashes
    month, template and assignments, and the replay matches on userId (items 30/80).
    `loggingOut` guards `performLogout`, or signOut's own `SIGNED_OUT` reads as the session dying
    and flashes the sign-in box before the reload it was already doing.
    `saveCurrentMonth` now passes the **captured** `key` rather than re-reading
    `settings.currentMonth` — the retry adds an await between attempt and write, which is exactly
    the shape item 32 is about.
    Verified across: already-expired-but-refreshable (recovers, 1 refresh, no false alarm), dead
    refresh token (specific toast + panel line + sign-in box, nothing recorded, one listener
    however many times it fails), refused-once, non-auth error, and a healthy close. The error
    toast is readable over the sign-in box in both themes (z 1100 over the overlay's 1000).

87. **It was never the sign-in — `month_closes` has RLS on and no policy.** Item 86 shipped with a
    message that was wrong, and the user rightly rejected it: "of course I'm signed in, I can see
    all my data". Two separate things were wrong with that reply.
    Seeing your data proves nothing on its own — `loadEverything()` runs once at init (item 80), so
    the whole screen is memory. **But the screenshot settles it anyway, and this is the useful
    part**: the sign-in box was NOT up, and `writeWithSession` only reaches `noteAuthLost()` when
    `ensureFreshSession()` has FAILED. So the session refreshed cleanly and the insert was refused
    `42501` regardless. The session was fine. The row is being refused.
    **A signed-in owner refused by `42501` on one table, while every other table writes normally,
    is RLS enabled with no policy on that table.** Deny-all applies to the owner too. Nothing shows
    until a write, because an unpolicied SELECT returns no rows rather than an error — which is
    also why `loadMonthCloses()` succeeds and `monthClosesAvailable` is true. `month_closes` has
    never recorded a row (closes start at 2026-11, item 60), so this has been broken since the
    table was made. The cause fits the two SQL Editor traps already recorded under "Schema
    migrations": the owner policies come from a single `do $$ … $$` loop SEPARATE from the create
    table blocks, and this table's first migration silently rolled back and was re-run on its own.
    **The item-85 probe cannot see this, and the note there saying the owner policy "is on and
    correct" was overclaiming.** An anonymous SELECT returns `200 []` and an anonymous POST returns
    `42501` whether the policy exists or does not exist at all — identical answers, so the control
    tables prove only that RLS is ENABLED. **Nothing reachable without a logged-in session can tell
    the two apart**; `pg_policies` in the SQL Editor is the only check, and
    `supabase/repair-month-closes-policy.sql` holds it in separately runnable blocks.
    So `writeWithSession` now tags a second refusal (`e2.afterRefresh`) and `describeDbError` has a
    branch for it that names the policy and hands over the `create policy` SQL. The plain
    "sign in again" message is kept for the case it is actually true: a refresh that failed.
    **Generalise**: a diagnosis that survives the evidence against it is worse than no diagnosis.
    The code already knew the session was fine — it had just refreshed it — and still said
    otherwise, because the error code was being read without the context of what had been tried.

88. **Closes can be deleted (not edited), and a sent goal keeps the card green.** Both asked for
    directly, once closes started recording.
    (a) **`db.deleteMonthClose(id)` + a ✕ on each record.** This relaxes item 56's append-only
    rule deliberately, and only half of it: there is still no `updateMonthClose`, because the two
    are not the same promise. A record you can quietly ALTER answers nothing — the figure it shows
    is no longer the figure that was acted on. Removing one takes the whole thing away in plain
    sight, and re-closing writes a fresh row with its own timestamp. Re-closing to add a second
    record is unchanged and still wanted.
    Confirmed with the figure AND the time in the question, since several closes on one month are
    told apart by exactly those two. Removed from `monthCloses` only after the delete lands, the
    mirror of `commitMonthClose` pushing only after the insert does, and through
    `writeWithSession` like every other write (item 86).
    **Deleting the only record un-closes the month**, and that cascade is correct, not a surprise:
    `awaitingClose`/`balanceCountsFor` (item 79) key on whether a record exists, so the bar goes
    back to "Closing totals" and the balance starts counting again. Verified end to end.
    (b) **`inHand` stopped subtracting a goal already marked as sent.** Every other term in
    `leftOverParts` is what is still OUTSTANDING — income not yet received, costs not yet charged
    — and the goal was the one exception, subtracted whatever its state. So a finished month with
    everything crossed off and the goal ticked came out at exactly `-goal`: **red, "over budget",
    for money that had already gone where it was meant to go.** Precisely the double-count
    `sweepDestinations` had to drop in item 76, in the other figure that reads the goal.
    Measured on a closed November: ticked → `$0.00` green, unticked → `-$1,000.00` red. The
    untick is what makes that a proof rather than a coincidence — the green comes from the tick,
    not from having stopped counting the goal at all.
    A fourth card state was NOT added: a sent goal simply skips the grey `zero` branch, so the
    card stays green and says `Goal sent — nothing left over`. Green here means the goal was met,
    not that money is spare, hence saying so in words. Genuinely over still goes red — a met goal
    does not make an overspent month fine. The label does not repeat the amount: the goal row
    sits ~20px beneath it carrying `Goal: $1,000`, and the card is 230px wide.

89. **The card is coloured by whether the goal is MET, and says what to transfer.** Asked for
    directly. Before this, a month that could not cover its goal went GREY saying "nothing spare
    for <saver>" — which answers a question nobody asked and reads as merely unremarkable, when a
    commitment has in fact been missed. The red branch above it (`headline < -0.5`) was **dead
    code**: the excess row is `Math.max(0, …)`, so the headline can never be negative while a
    misc saver is picked. Removed with the rewrite.
    Now, with a goal set: **short → red card, "Not enough for your goal" + `$819.35 short of
    $1,000.00`**; **covered → green, "Enough for your goal" + `Transfer $1,680.65 to Misc`** (or
    "Nothing spare for Misc" when the figure is zero — green still, since item 88's rule is that
    green means the goal was met, not that money is spare); **already ticked sent → green, "Goal
    already sent"** with the transfer line, the whole figure now flowing to the misc saver.
    The sentence goes in `#goalStatus`, the line under the goal row, which had been an unused
    empty element — the verdict is the label and the action is below it, so the two don't compete
    for one line.
    **Nothing new is computed.** `sweepDestinations(monthSweepFigure())` was already being called
    in `updateSummary` for the headline; it is now called once and read twice (`goalDest` and the
    excess row). So the shortfall is net of everything held back — items not crossed off, the
    levelling reserve, the runway to the next pay — for free. **Gated on `showingSweep`, i.e. an
    excess saver must be picked**, deliberately: without that gate `monthSweepFigure` would start
    running on renders that currently skip it, and it calls `laterPeriodCreditsInBalance()`, which
    walks every loaded transaction. Same hot-path rule as items 58 and 59.
    **A third line of status would have been silently cut off, and this was measured, not
    guessed.** `.assign-card` is a fixed 150px with `overflow:hidden` and centres its contents, so
    overflow is clipped at BOTH ends — `scrollHeight` reports nothing wrong (it read 150 either
    way). Measuring the inner div against the card's content box is what shows it: a long saver
    name gives 143px of content into 130px. Every label that comes with a goal box is a single
    short verdict, so `.assign-card.with-goal-status .lbl` drops the two-line reservation and
    recovers 15px — 127 into 130. **Generalise**: `scrollHeight` is useless on an `overflow:hidden`
    flex box that centres its child; measure the child.
    Verified in the harness across short / covered / nothing-spare / already-sent / no-goal / no
    balance / no excess saver, at 1280 and 375, both themes, with the `mark sent` button driven
    for real (headline $1,680.65 → $2,680.65, label follows). Harness note: no Up data at all is
    needed — a `$`-marked template income line plus one `txAssignments` row dated on a real payday
    anchors the whole pay schedule through `payAnchorFromPayLine()`, and `balance_mode:'manual'`
    supplies the balance. Seeded against the user's own numbers it reproduces their December
    exactly: reserve $1,200 to Feb 2027, next extra pay Mar 2027, runway 6 days at $103.23.

90. **The Budget card counted a whole month's costs against a balance its pay had not reached.**
    Reported as "November's close asked me to leave an amount back and then in December I am
    suddenly $1.1k short of my goal". Reproduced exactly in the harness on 5 December (pay not
    landed, nothing crossed off, balance = only what November's close left behind): the card read
    `$1,100.00 short of $1,100.00` on a month that was **$5,600 up** by `leftOverParts().inHand`.
    **`monthSweepFigure` was unbalanced for an open period.** `heldRemaining` subtracts everything
    the month has still to pay, but item 69 had removed `unreceivedIncome` — rightly, for the
    close, where the figure is cash about to leave a real account. Item 70 then pointed the Budget
    tab's headline at that same figure, and item 89 pointed the goal verdict at it too. So from
    the 1st until the last pay of the month landed, the card was wrong by exactly the income still
    to come. It is not a conservative figure, it is a half-projection: subtract the costs ahead,
    ignore the income ahead.
    `incomingThisPeriod(key, unreceived)` is the mirror of `heldBackRemaining`, **gated on the
    same `isClosedPeriod` test** — so both terms are present together or absent together, and
    `fig.amount` is untouched. `fig.projected` is the same sum with the income in, and only the
    Budget card uses it (`sweepDestinations(fig, true)`). **On a closed period the two are the
    identical number**, which is every month that actually gets closed — verified byte-for-byte
    with $7,800 of unreceived income deliberately sitting on a finished November, and
    `closeFigureNow()` still replays `amount` to the cent with no change of its own.
    **Two figures, deliberately, against item 56's rule** — because they are not the same thing.
    "What may leave the account now" and "where will this month land" differ only while a period
    is running, and only the first moves money. The close panel's own check says the difference
    out loud (`not in this figure` · `Budget tab: $4,580.65`), the same way items 69/73/76 announce
    terms left out.
    Wording follows the same split: `Transfer $X to <saver>` only on a closed period, where the
    figure is cash; while the month runs it reads `$X to <saver> at month end`, because asking for
    a transfer the month's pay has not all arrived for is the overdraw item 69 was about.
    **The control that makes the fix meaningful**: an open December whose costs are raised to
    $9,000 still goes red and still says `$1,100.00 short`. The fix adds the missing term; it does
    not make everything green.
    **A chip was clipped and the measurement said it wasn't.** `.mc-chip` reported
    `scrollWidth === clientWidth` because the chip was not clipping its own text — `.mc-list`
    (`overflow:hidden`) was clipping the 301px chip inside a 286px row. Item 83's trap again, in
    the other direction: measure the child against its CONTAINER's right edge, not against itself.
    Found by screenshotting at 375. Chips are now fragments (96px, 126px into 270px), and a sweep
    of every chip in the panel confirms none of the others overflow their row.

91. **The close panel and the Budget card contradicted each other about the same goal.** Reported
    from a screenshot: the card read "Enough for your goal · $2,073.30 to Misc stuff at month end"
    while the panel beside it read "NOTHING SAFE TO TRANSFER −$2,620.87" with "Goal $0.00 ·
    $1,100.00 short of $1,100.00". Both off the same data, both correct by their own rule, which
    is the worst kind of wrong. Asked as "is it not accounting for my live spending balance?" — it
    was: `Spending balance $2,756.65`, live from Up, the first line of the sum.
    Item 90 gave `monthSweepFigure` two answers (`amount`, cash now; `projected`, where the month
    lands) and pointed only the Budget card at the second. The panel kept the first, so for the
    whole of a running month the two screens disagreed by the income still to come.
    **A month that has not finished cannot be closed**, so for one the panel is a preview and has
    to answer the same question the card does. `projecting = !isClosedPeriod(key)` now selects the
    figure, the split (`sweepDestinations(fig, projecting)`) and the wording throughout:
    `Heading for <saver> at month end` / `Not on track to transfer anything` while it runs,
    the existing `Safe to transfer out of spending` / `Nothing safe to transfer` once it is over.
    The derivation gains `Income still to come +$7,800.00` with the clock icon, in the ordinary
    ink rather than `--debit`, so the one positive term is visibly not a deduction.
    **Item 69 is untouched on the only screen it was about.** On a closed period `incoming` is 0,
    `projected === amount`, no income term is drawn, and the chip reads "not counted — only money
    already in the account". Verified against a finished November holding $7,800 of deliberately
    unreceived income: `SAFE TO TRANSFER OUT OF SPENDING $1,970.97`, identical figures, and a
    recorded close replaying through `closeFigureNow` to the cent.
    `commitMonthClose` records **whatever the panel showed** (`projecting ? projected : amount`),
    because a receipt that disagrees with the screen it was taken from answers nothing — and
    `closeFigureNow` gained the matching `incomingThisPeriod` term beside `heldBackRemaining`,
    both recomputed from current totals since those are precisely what an edit moves.
    **`projecting` and `incoming` go INSIDE `breakdown`**, not beside it: `db.saveMonthClose`
    inserts named columns only and `breakdown` is the jsonb one, so a new top-level field would
    have been dropped silently on the next load. Checked by reading it back out of the fake db.
    **Harness trap, new one**: the Browser pane served a CACHED copy of `index-test.html` on a
    fresh `preview_start` at the same URL and port, so a verified-wrong panel was really the
    previous build. `Cache-Control: no-store` from the scratch server did not prevent it. The
    tell was `grep` finding the new strings in the served file while the page did not have them.
    Navigate to `?v=N` after rebuilding.

92. **Income that had already landed was still counted as "still to come".** Reported as four
    "Mums work" lines sitting uncrossed on December. They were not a template leftover and not a
    bug in how lines are created — **nothing in this app ever crosses an income line off.**
    `duplicateMonth` and the build-from-template path both set `charged:false` on every income
    line; item 50 only crosses off a line a transaction CREATES; and `applyTxAmountToItem` sets an
    income line's amount from its transactions while deliberately leaving `charged` alone. So
    ticking an income line is purely manual, and `monthTotals.unreceivedIncome` — `income` minus
    the ticked ones — means "lines I haven't ticked", not "money that hasn't arrived".
    That term is then added to the live balance in `leftOverParts().inHand` and, since item 90, in
    `monthSweepFigure().projected`. **A pay that has landed is in the balance AND in that term: the
    same dollar twice.** Measured on a seed of their shape — balance $4,880.83 already containing
    $4,294.17 of landed-but-unticked income — the card promised `$5,355.65 to Misc` where the
    truthful figure is `$1,061.48`. Overstated by exactly the landed total.
    `unreceivedIncomeNow(m)` nets it off per line: `amount − linked transactions`, floored at 0,
    skipping lines already ticked. **Per line, not in total**, so an amount typed back up above
    what landed still counts the difference ($3,600 landed against a hand-typed $4,000 → $400
    outstanding). `leftOverParts` overrides `t.unreceivedIncome` with it.
    **It cannot live in `monthTotals`**: `getTxsForItem` is keyed on the open month, and the
    dashboard and insights call `monthTotals` for other months. `receivedIncome` is deliberately
    left as it was — its only reader (`anyChargedNow`, the "Uncross all" button) asks whether
    anything has been crossed off by hand, which a landed transaction does not answer, so the two
    no longer sum to `income` on purpose.
    The alternative — crossing an income line off automatically when its pay lands — was rejected:
    it relitigates item 50's recorded decision, and it is wrong for a line only partly paid.
    Verified: ticking the genuinely-due line by hand gives 0 rather than subtracting twice;
    excluding a landed transaction puts it back to outstanding; and on a CLOSED November holding
    $3,600 of landed-but-unticked pay, `incoming` is still 0 and `amount === projected`, so items
    69 and 91 are untouched on the only screen a close is taken from.
    **Generalise**: a figure named for a fact about the world ("not received") but computed from a
    manual flag is only as true as the user's bookkeeping — and when it is added to a real balance,
    the gap between the two is a double count, not a rounding error.

93. **An income line now crosses itself off when its pay lands.** The follow-on to 92, which made
    the FIGURES read a landed pay correctly while the row still showed as outstanding — the ledger
    contradicting its own numbers. This relaxes item 50's "assigning onto an existing line crosses
    nothing off" **for income only**, and the asymmetry is the point: a charge against Food does
    not mean Food is done for the month, where a pay arriving IS that income line being paid.
    `applyTxAmountToItem` sets `charged` on an income assignment, which covers every path that
    attributes one (the assign modal, confirm-guess, create-and-assign, the auto-rules, the saver
    batch). It can cross off unconditionally because that same function has already rewritten the
    line's amount to what landed — for income there is no "partly covered" state to get wrong.
    **The mirror matters as much**, or a line sits struck through at $0 forever:
    `reverseTxAssignment` un-crosses an income line once its LAST linked transaction goes, which
    covers unassign, re-point and exclude since all three share it. The transaction being reversed
    is still in `txAssignments` at that moment, so it is excluded by id rather than by count.
    The re-file path (`refileAssignmentsToCurrentMode`) sets both ends itself, as it already does
    for the amounts: destination crossed, source un-crossed when nothing is left linked — beside
    the existing rule that puts the template estimate back there.
    `crossOffReceivedIncome()` in `finishLoadMonth` brings months saved before this rule into line,
    using the same test as `unreceivedIncomeNow` so the ledger can only ever agree with the
    figures. It writes, so each month is corrected as it is first opened.
    Verified end to end: a pay landing crosses the line and drops "income still to come" to 0; a
    second transaction on the same line keeps it crossed and raises the amount; removing one of
    two leaves it crossed; removing the last un-crosses it; excluding one un-crosses it; a COST
    assignment still crosses nothing; and moving a pay to a month that does not exist yet builds
    January from the template with Parkhound crossed off and every other line not, while December
    puts the estimate back and un-crosses it.
    Note what this does NOT change: `unreceivedIncomeNow` still nets against transactions rather
    than trusting the flag, so the figures stay right even where the two drift apart (a line
    un-ticked by hand, or a month not yet opened since this shipped).

94. **The close panel's headline named the misc saver but held the whole sweep.** Reported from a
    screenshot: the Budget card said `$2,073.30 to Misc stuff at month end` while the panel beside
    it said `HEADING FOR MISC STUFF AT MONTH END $3,173.30`. Both figures were right and the split
    below them was right too — `$1,100` to the goal saver plus `$2,073.30` leftover IS `$3,173.30`.
    Only the LABEL was wrong, and it had been since item 91 wrote it: item 67 moved the goal out of
    the deductions and into the split, so the panel's figure is everything leaving the spending
    account, not what reaches one saver. Naming that saver on the total guaranteed it would
    contradict the card, which quotes the leftover row alone.
    Now `Heading out of spending at month end`, parallel to the closed-period
    `Safe to transfer out of spending`, which never named a saver and was always right. The card's
    own labels are unchanged — there the figure really is the excess destination.
    **Generalise, and this is the third time in this file**: a label that names a destination has
    to be checked against the figure beside it every time the figure's composition changes. Item
    59 is the same bug with a sign instead of a destination.
    Verified all four branches live: open/positive, closed/positive, open/negative
    (`Not on track to transfer anything`), closed/negative (`Nothing safe to transfer`), with the
    split summing to the figure in both periods and the card's Misc figure equal to the Leftover
    row to the cent. Checked at 1280 and at 375 in dark — the pill wraps to two lines, as the old
    one did.

95. **A close check names the income lines with nothing behind them.** The income-side mirror of
    "budgeted above its transactions". "Income has not arrived yet" gives the money; this names the
    LINES, which is what tells apart "it genuinely has not landed" from "it landed and was never
    attributed" — and on an open month the figure ADDS that money, so which of the two it is
    matters before a transfer.
    **Deliberately carries no dollar figure**: it would be the `duein` total again in all but the
    partly-linked case, and two rows showing one number read as two problems.
    `warn` only once `isClosedPeriod` — a month still running simply has income that is not due
    yet, the same routine-case rule item 82 gave the period check. Gated on `upToken`, since with
    no bank connected nothing can be behind anything and every line would flag. Lines crossed off
    by hand are left out: that tick is someone saying the money arrived, and a warning they could
    only clear by linking a transaction that may not exist is pure noise.
    **Found by screenshotting while verifying it, not by reading**: item 91's own chip,
    `not counted — only money already in the account`, was 279px in a 282px `.mc-list` and rendered
    as `…already in the accou`. Item 90 is the same bug and its rule was followed here — chips are
    fragments now (`not counted` · `cash in the account only`, `counted` · `month-end projection`).
    That one slipped through because it was measured against the chip's own `scrollWidth`, which
    is exactly the trap item 90 recorded. **Measure every chip's right edge against `.mc-list`'s,
    with the panel open, at the pane's real width** — the panel is ~360px whatever the window is,
    so a desktop test is not the generous case.
    Verified: no token → silent; open month with one unlinked line → ok, named; every line linked →
    "Every income line has a transaction behind it"; a hand-ticked line → left alone; nine unlinked
    → six names plus `+3 more`; closed November → warn with the explanation.

96. **The monthly saver batch files itself.** Asked for as "make the link and cross off feature
    automatically look for those connected monthly transfers (based off the template) and auto
    link/cross off without me prompting". The machinery all existed — item 43's banner resolves
    each transfer through its saved `transferRules` entry or, failing that, `findTransferGuess`
    (the saver's Up display name against TEMPLATE item names) — it just waited for a press.
    What was actually in the way is that `autoApplyTxRules` treated the two routes differently:
    a transfer with a saved RULE already auto-linked, while one matching only by template name
    fell into `if(isCoverOrTransfer && !transferRule)` and was **excluded on sight**. That branch
    fires once and only once, so the exclude was permanent and the banner was the only way back.
    Now `transferTarget = transferRule || (inBatchWindow ? findTransferGuess(...) : null)` gates
    that branch, and `dest.item.charged = true` after `applyTxAmountToItem` does the cross-off
    half. `inStartOfMonthTransferWindow(t)` was lifted out of `transferBatchCandidates` so the
    auto path and the group detection cannot disagree about what the batch is.
    **Three deliberate limits.** The template route is window-gated (48h from the 1st) while the
    saved-rule route stays as it was: a one-off top-up to a mapped saver mid-month is not the
    line being settled, and a name match is a weaker signal than a rule someone saved. The
    cross-off is window-gated too, and skipped when `routeThroughOverflow` moved the transaction
    — the row it landed on is not the one the transfer was for. And **no rule is written**: the
    banner's commit saves one, but a rule applied silently freezes a wrong name match into a
    settings list nobody looks at, where the match simply re-derives each month and a renamed
    item fixes itself.
    **Adjacency is deliberately NOT required here**, unlike the banner's "must be touching another
    transfer" rule. That rule exists because a commit acts on a whole run, and it is computed over
    `visibleUpTransactions()` — so it moves with the active search filter. Attribution must not
    depend on what is on screen.
    **The race that would have been permanent**: `upAccountNameCache` is filled by the `/accounts`
    response, which lands after the first `autoApplyTxRules`. Without a guard, every batch
    transfer would hit the default-exclude branch before its saver had a name, and that branch
    never fires twice. A first-seen batch-window transfer with no cached name is now left
    completely untouched for a later render to decide.
    Verified against a fake Up API with three adjacent 1 Dec transfers, savers named after
    template items and **no saved rules at all**: all three linked, all three rows crossed off,
    amounts exact, banner gone, `transferRules` still empty. Controls — a 10 Dec top-up to the
    same saver is still excluded and leaves its item untouched; a transfer the user had already
    excluded stays excluded; a saver whose name matches nothing in the template is excluded as
    before; and one whose name is unknown is untouched, then links correctly on the next run once
    the name arrives.
    The banner is untouched and still earns its place: manual drags, and savers that resolve to
    nothing.

97. **Nothing was learned across a refresh: the guesser compared a column that does not exist.**
    Reported as "I keep needing to attribute ptv transactions to ptv, why is it not learning".
    `findRawGuessForTx`'s copy-a-past-assignment strategy tested `a.merchantKey !== key`, but
    **`merchant_key` and `category_name` are not columns on `tx_assignments`** (nor is
    `categoryName`, already noted in items 29/49/51) - so `loadTxAssignments` returns every row
    with both undefined and the loop matched NOTHING after any reload. Only assignments made in
    the same session could ever be copied. Measured in the harness: with a November PTV
    assignment stored, a December PTV charge was guessed as **"Eating out"** - the closest-amount
    fallback - rather than ptv. A wrong chip every time, which is the manual work being reported.
    Both are recomputed from what IS stored. Direction cannot come from `tx_amount` (absolute),
    so it comes from the side of the ledger the assignment landed on: `catId === 'income'` is a
    credit, anything else a debit. The category comes from `findCatById` and, when the stored
    catId belongs to another month (the usual case - every month gets fresh ids), from whichever
    category here holds an item of that name. **Always recomputed, never trusted when present**,
    so one answer holds either side of a reload.
    `pastAssignmentsByMerchant()` indexes them, keyed on `txAssignmentsVersion` (item 84): the
    guesser runs per rendered row against 1000+ assignments, so a per-pairing `extractMerchantKey`
    would be N*M regexes a render. Measured 32ms for 400 guesses over 1505 assignments, build
    included. Newest first, so the guess copies the most recent decision. Excluded assignments are
    skipped (they would otherwise seed a guess from a transaction deliberately thrown out), and a
    pairing that does not resolve in the month on screen is skipped rather than returned - an
    unconfirmable chip also stops the strategies below it being tried.
    Verified end to end: hold the chip once -> rule saved -> after a reload all three PTV charges
    auto-assigned with no interaction, item at $27.60. Controls - the real pay still copies the
    income line; a different payer sharing its first word still does not (that guard only ever
    ran now that the loop matches at all); a PTV CREDIT does not inherit the outgoing memory.
    **`resolveAssignmentCatEmoji` has the same stale field and is NOT fixed** - it reads
    `assignment.categoryName`, so after a reload every assigned row in the Up tab falls through
    to the keyword guess. Cosmetic, and out of scope for this report.
    **Generalise**: a field written in memory but never stored is indistinguishable from a working
    one for the whole session that wrote it. Anything compared against a loaded row has to be
    something `db.load*` actually returns - check the schema, not the object you remember building.

98. **Rejected: writing a merchant rule automatically after a repeat assignment.** Offered as the
    other half of item 97 and asked for, then withdrawn once it existed — "I do want control, I
    don't want it to auto assign after the 2nd time I assign it a certain way." Built, verified
    and reverted in full (`e60aa8a`, reverted the same day; the implementation is in git if it is
    ever wanted again). It wrote a `tx_rules` row once the same merchant had been assigned by hand
    to the same item twice, counted off the assignments themselves, worked out before the bulk
    apply, refusing where a rule existed, where the pairing was blocked, and for the income
    source's pay.
    **The principle to keep: a rule is a standing instruction about money, so it is given, never
    inferred.** Repetition is evidence of a habit, not consent to automate it — and a rule written
    from behaviour lands in a list nobody opens, doing something silently that was never asked
    for. The same reasoning item 96 gives for not saving a transfer rule from a name match.
    What the report actually needed was item 97 (the guess was broken) plus knowing the gesture:
    **press and hold the `?` chip** to confirm and always remember, **hold the ×** to never suggest
    that pairing again, or the ✓ on the popup after assigning through the search box. Reviewed and
    removed under Manage rules on the Up tab. If that keeps being forgotten, the answer is to make
    the gesture discoverable — not to take the decision away.
    Went with the revert: `.toast.wide` (the explicit width a toast carrying a sentence needs,
    since `.toast` is `left:50%` with no `right` — at 375 it rendered 188px wide and 130px tall,
    the item-85 trap in the plain toast). Worth re-adding the moment any toast carries a sentence
    again; nothing in the app does today.

99. **"Always send this here" is a checkbox in the assign dialog now.** The conclusion of 97/98:
    the guess was broken, auto-learning was the wrong answer, and what was actually missing was a
    visible way to give the instruction. The two that existed were press-and-hold on the `?` chip
    (invisible unless you already know) and a 9s popover anchored to the row AFTER the assignment
    (which you had to catch, and which asked after every single one). `#txAssignAlways` sits
    between the search box and the item list, so it is set before the click that assigns, and
    `applyAlwaysRuleFromModal()` is now the only thing besides the hold that writes a positive
    `tx_rules` row.
    **It states the rule that already exists rather than asking a question about nothing**: open
    it on a merchant you have a rule for and the box is ticked, the label reads
    `Always send "X" here — now goes to "Y"`, and the minimum is filled in. So the same control
    creates, re-points, sets a minimum on, and (by unticking) retires a rule. **Unticking really
    does delete it** — leaving it would make the box a lie about what happens to the next
    transaction from that merchant.
    The old `maybeShowRememberPopup`/`showTxRememberPopup` are deleted (−~60 lines) along with
    their `.tx-remember-threshold*` CSS; the threshold ($) option they alone carried is the
    `Only above` field, revealed when the box is ticked. `maybeShowTransferRememberPopup` STAYS
    and still shares `.tx-remember-*`: a transfer is keyed on the destination ACCOUNT, not on a
    merchant key derived from its description (identical across every saver), so the checkbox
    would have nothing to key on — which is also why the row hides itself for one.
    `.toast.wide` is back, for the reason item 98 said to expect: `.toast` is `left:50%` with no
    `right`, so its shrink-to-fit box is half the viewport and `max-width` cannot widen it. The
    assignment toast now carries the rule sentence, which measured 188px wide and 130px tall at
    375 without it.
    Verified against a fake db with real latency: unticked by default on an unknown merchant;
    ticking reveals the minimum; picking a line writes and stores the rule, says so, and the two
    other transactions from that merchant assign themselves on the same render ($27.60). Reopening
    shows ticked + "now goes to ptv". Unticking and picking deletes the rule and says so. A $20
    minimum assigns the $45 one and correctly leaves the $9.20 ones alone with no guess. The
    create-a-new-line path takes the checkbox too (Spotify created, rule written, the second
    Spotify assigned onto it). A transfer hides the row. 1280 and 375, both themes, no overflow.
    **Patching trap, cost one failed run**: `index.html` in the working copy has MIXED line
    endings — git checks it out CRLF (`core.autocrlf`) while every block written by a script
    since is LF — so a multi-line search string matches or doesn't depending on which part of the
    file it lands in. Normalise with `-replace "`r`n", "`n"` before matching and write LF; git
    stores LF either way, so the commit is unaffected.

100. **The always-send control: saves on the press, and says where the money goes.** Reported off
    a screenshot of the real thing — "make the check box less browsery and also it's unclear if
    it's saving and currently assigned to always be attributed to the place I assigned". Three
    separate faults in item 99's first cut, all of them about state being left to inference.
    - **It saved nothing until a line was picked.** Ticking the box and closing the dialog did
      exactly nothing, and the usual way you reach the dialog is from a transaction that is
      ALREADY attributed — there is no line left to pick. So the honest reading of "is it
      saving?" was no. Pressing it now writes the rule there and then, against
      `currentAssignedTarget()` (the item this transaction is on, category resolved through
      `assignmentCategoryName` since `categoryName` is not a column), with a toast, and
      `renderUpTxList()` so everything else from that merchant files itself immediately.
      With nothing attributed yet there is no destination to name, so it arms instead and the
      label says `applies to the line you pick below`. Pressing it again retires the rule on the
      spot, also immediately.
    - **It never said where the rule sends things.** Four labels now, one per state: off with a
      target `Always send "X" to "Y"`, off without one `Always send "X" here`, on
      `Always going to "Y" — tap to stop`, armed `Always — applies to the line you pick below`.
    - **It was a native `<input type="checkbox">`**, which renders as the browser's widget and
      reads as a form rather than as part of this app — the same complaint that took the Tech
      table's date cell off `<input type="date">` (item 54). Now a `<button aria-pressed>` with a
      drawn box: `--gold-bg`/`--gold` when on, a CSS-drawn tick that scales in.
    Also fixed here: the dialog's "Currently attributed to" line read `ptv` with no category,
    because it used `existing.categoryName` — the item-97 stale field again, in a third place.
    **Colour check, in both themes, on the ground it actually sits on** (item 64's rule): on is
    `--gold-bg` rgb(234,240,254) light / rgb(30,42,70) dark against a `--surface` dialog of
    rgb(255,255,255) / rgb(24,27,34) — clearly distinct in both. **Off is `--paper-dim`
    rgb(26,29,36) against rgb(24,27,34) in dark, i.e. the fill is invisible and the `--rule`
    border does all the work.** Left as it is deliberately: that is exactly how the search input
    directly above it reads, so the control matches its own dialog rather than standing out
    wrongly. Worth knowing before "fixing" it.
    **`getComputedStyle` right after a click reads the MID-TRANSITION value** — item 41's trap,
    hit again: the row transitions `background-color` over .15s, so the first read after toggling
    reported a light background in dark mode and looked like a theme bug. Read it after the
    transition, or set `transition:none`.
    Verified across all four states, both themes, 375 and desktop: press with the transaction
    already assigned (rule written, stored, toast, other two transactions filed, $27.60), press
    again (removed, stored empty), arm-then-pick, a minimum typed afterwards rewriting the rule,
    reopening showing on + target + minimum, and a transfer hiding the row.

101. **The close swept out the rent.** Reported as "I transferred out my excess... that left me with
    $600 or so. I didn't have enough for my rent of 2390 — I pay it every month on the 7th."
    `spendRunwayInfo()` (item 78) is the only term whose job is "leave enough to reach the next
    pay", and it was a **flat daily rate**: the coming month's budget ÷ its days, × the days to the
    first pay. A rate cannot express a lump. $2,390 of rent averaged over 31 days is $77 a day, so
    a close on the 1st with a pay on the 9th kept back nine days of it — about $694 — and let the
    other **$1,696 go to the savers**. Reproduced on their shape (fortnightly anchored 25 Nov, pay
    9 Dec, balance $5,000): runway $1,423.55, sweep $1,461.06.
    Nothing else covered it, and both of the other terms were checked rather than assumed: items
    not crossed off are already zeroed on a closed period (item 73), and the levelling reserve is
    about income timing ACROSS months — it happened to cover rent in one seed and is $0 in most
    months, so it is not a defence.
    `datedTemplateCharges(key)` reads `item.dueDay` off the template item (JSONB, no migration,
    same as `overflowTo`/`autoTransfer`) and `spendRunwayInfo` adds any charge falling on or before
    the pay **in full**. Dated lines come out of the averaged rate entirely, which is the half worth
    understanding: their whole amount is added back when they fall before the pay and **none** of it
    when they fall after, so averaging them as well would both under-reserve the near ones and
    reserve a slice of the far ones. Verified: due on the 7th → $3,119.68 kept back (+$1,696.13,
    exactly the share that was leaking); due on the 20th → $677.42, i.e. LOWER than before, because
    the pay covers it; due on the 9th → counted in full, the pay day itself being inclusive.
    The day is clamped to the month's length, so the 31st is 28 Feb rather than 3 March.
    **One control, not a fourth button.** `.del-cell` holds three 24px buttons in 84px and item 78
    already records that a fourth does not fit. The old two-state `↗` auto-transfer toggle became
    `#tplWhenPanel`, "When does this leave?": spread over the month / out to a saver on the 1st
    (`autoTransfer`, unchanged storage, so nothing already marked was lost) / charged on a set day,
    a 7-wide grid of 1–31. They are the same question with different answers, which is why one
    control is right rather than merely cheaper. Three states in one button: the day number, the
    arrow, or a calendar. Pressing the day already set clears it.
    **The warn is the part that stops it happening again**, since nothing in the app can know when
    a charge lands. It is keyed on CONSEQUENCE, not size — `amount × (1 − days/daysInMonth)`, what
    the runway would miss if that line turned out to be charged early, against `SPEND_CUSHION`
    rather than a second invented number. And it is **answerable**: `item.spread` records "yes,
    this one really does trickle out" and the line stops being listed. A warning with no way out
    only teaches you to stop reading the screen (items 56, 95) — without that flag it would have
    listed Eating out forever.
    **Two screenshot-only findings**, neither visible in the code:
    - A bare day number sits immediately right of the right-aligned amount, so "2390" and a day of
      "7" read as one number, 23907. The day state now has its own `--gold-bg` tile.
    - **`.amt-wrap` is a fixed 110px inside a template amount column that item 78 narrowed to
      92px** — 68px of content box. It had been overflowing 42px into the buttons beside it ever
      since, so a four-figure amount overlapped the controls; their rent is four figures.
      `.template-cats .amt-wrap{width:auto; flex:1 1 auto; min-width:0}`. Pre-existing, found by
      zooming into the row. Five-figure amounts now scroll inside the input instead, which at least
      shows.
    Also: `chipName()` caps an item name at 16 characters inside a check chip. A 31-character name
    ran 39px past `.mc-list`, which is `overflow:hidden` — the item-83/90/95 trap for the fourth
    time. **The first fix was wrong and is worth remembering**: `max-width:100%` on `.mc-chip`
    ellipsised chips that fit the panel perfectly well, because `.mc-chips` is ~188px while the row
    it sits in is 270–286px. Cap the one part that can be any length, not the chip.
    **Known limit, deliberate**: this answers "is the money there on the day it is charged, before
    the next pay". A charge falling AFTER the pay but bigger than the pay is a cashflow projection
    and is out of scope. (Recurring costs were out of scope here too — item 102 brought them in.)

102. **Recurring costs feed the runway from their own charge dates.** Asked for straight after 101.
    `recurring_costs` already holds `date_charged` and `every_weeks`, so the next charge date is
    derivable without anyone setting a day by hand — and a recurring cost IS a lump, which is the
    exact shape item 101 is about.
    **The thing to understand is that a recurring cost has TWO amounts**, and they are never equal:
    its template line carries the monthly SET-ASIDE (`recurringMonthlyAmount().monthly`) while the
    table carries the CHARGE. So a dated entry now has both — `lineAmount`, what comes back out of
    the averaged daily rate, and `amount`, what is reserved on the day. For a plain `dueDay` line
    the two are the same number, which is why the one structure serves both.
    `datedTemplateTotal` → `datedTemplateLineTotal`, since `everydayTemplateCost` wants the line
    amounts; summing the charges there would have over-subtracted by the difference.
    `recurringNextCharge(rc, from)` steps forward from `date_charged` by whole cycles until it
    reaches `from`. Stepped rather than taken as-is because `recurringMonthlyAmount().nextDate` is
    exactly ONE cycle past `date_charged` and is never advanced past today, so an overdue row would
    have answered with a date in the past.
    **The saver link is the discriminator, and the asymmetry is the point.** With a saver linked the
    money provably sits outside spending and is transferred in to meet the charge, so only
    `max(0, cost − balance)` has to be in the account; with no saver linked, the full cost, because
    "I have not told the app where the money is" must not read as "assume it is covered". A charge a
    saver fully covers emits an entry flagged `coveredBySaver` and reserves nothing — and its
    set-aside deliberately STAYS in the averaged rate, since that money really does leave the
    spending account over the month. The covered ones are named in their own chip
    (`Swim lessons: from its saver`), for item 68's reason: nothing kept back is only true if the
    cover transfer actually happens, and an invisible assumption cannot be checked.
    Precedence: `autoTransfer` on the line still wins outright; a hand-set `dueDay` wins the DATE
    but the table still owns the AMOUNT (items 25/39's rule for every source-synced line); otherwise
    the date is derived. Only a charge falling inside the coming month counts — one further out
    leaves its set-aside in the average exactly as before.
    The lumps warn from 101 now skips any line backed by a recurring cost that HAS a `date_charged`,
    whether or not its next charge lands in the coming month: the app knows its schedule, so there
    is nothing to ask. One with no date is still listed, which is right — it is a lump nobody has
    dated. The Template tab's control says so too: the tooltip reads "charged on the date your
    recurring costs table gives it", and the panel carries a note with the charge, the date and
    whether a saver meets it.
    Verified on a December runway (pay 9 Dec, four recurring costs): Ballet $480 on 4 Dec with no
    saver → kept back in full; Swim lessons on 5 Dec with a saver holding more than its cost →
    covered, $0, named; Insurance on 8 Dec with a saver $400 short → exactly $400 kept back; Dentist
    on 20 Dec, after the pay → nothing. Runway $1,618.55 → $2,097.90, so the sweep fell by the same
    $479.35. Controls: moving Dentist before the pay adds exactly its full $500; topping the
    Insurance saver past its cost removes the $400 AND puts its set-aside back in the rate
    (+$62.91); linking Ballet to an EMPTY saver changes nothing, so a link alone excuses nothing; a
    hand-set day moves the date and keeps the $480; `autoTransfer` removes it entirely; clearing the
    charge date returns it to the average and re-lists it as a lump once it is big enough.
    `.leaves-panel` gained `max-width:264px` — the note pushed the floating panel to 457px wide.

103. **The Template tab's card now answers the goal question.** Reported from a screenshot of
    `-$17.65 / Short — nothing for 🍀 Misc stuff`: "it is unclear if my goal amount will be met".
    Item 89 gave the BUDGET card the rule that whether the goal is MET is what it is coloured by
    and what it says; `updateTemplateSummary` was never brought along, even though its comment
    claims to mirror `updateSummary`. So the one card you look at while editing the template — the
    document the goal is actually designed against — named the misc saver and left the goal
    unanswered. The colour was already right (`leftOver < 0` ⟺ the goal is short, since
    `leftOver = income − costs − goal`); only the words were missing.
    `#tplGoalStatus` is the template's copy of `#goalStatus`, reusing `.goal-status` and
    `.with-goal-status` as they are. With a goal set: short → red, `Not enough for your goal` +
    `$17.65 short of $1,100.00`; met → green, `Enough for your goal` + `$1,400.00 to <saver> each
    month`, or `Nothing spare for <saver>` at exactly zero, which stays GREEN per item 88's rule
    that green means the goal was met rather than that money is spare.
    **Costs above income gets its own diagnosis, and that is the part worth keeping.** The
    headline cannot tell the two apart — it is `income − costs − goal` either way — so a template
    overspending by $500 with a $1,100 goal reads `-$1,600` beside `$1,100 short of $1,100`, which
    invites "I am $1,600 short of my goal". `overspend > 0.5` now wins the branch and says
    `Costs are over your income` + `$500.00 over — your goal gets nothing`. The shortfall is
    `goal − clamp(income − costs, 0, goal)`, floored and capped, so it can never exceed the goal.
    The no-goal states lost their now-false wording too (`Breaks even, after your goal` →
    `Breaks even`, `Over budget once your goal is set aside` → `Costs are over your income`).
    Verified across all eight states at 1024 and 375 in both themes, with the inner div measured
    against the card's content box each time (item 89's rule — `scrollHeight` is useless on an
    `overflow:hidden` flex box that centres its child): worst case 81px into 95px on mobile, with
    a deliberately absurd 44-character saver name. No page overflow.

104. **A cost line crosses itself off once its transactions use its budget up.** Reported as "the
    auto assigner assigned my payment to my real estate as rent in my months items but did not
    cross it off automatically". The behaviour was deliberate — item 50 only crosses off a line a
    transaction CREATES, and item 93 extended it to income only, on the stated reasoning that one
    charge against Food does not mean Food is done. Asked which rule they wanted, the answer was
    **"any line once its budget is used up unless it's a monthly aportioned item like groceries or
    ptv for example"**. Implemented as excluding every `isSourceSyncedItem` line, which is broader
    than the two names given: Groceries and Monthly Costs rows are the apportioned ones, and Tech
    and Recurring are in for a stronger reason — their amount is a figure their own table owns, so
    comparing transactions against it is not a budget test at all.
    **The budget is `item.planned`, not `item.amount`.** `applyTxAmountToItem` overwrites `amount`
    with the transactions' own total the moment one lands, so by the time this question is asked
    `amount` has stopped being the budget — it IS the thing being compared. `planned` was already
    written by `buildFromTemplate`, `duplicateMonth`, `createAndAssignItem`, the add-item paths and
    `normalizeMonth`, and **read nowhere**, which is exactly what made it the right field. A
    `planned` of 0 is "no budget set", never "a budget of nothing" — the same reading `overflowTo`
    gives a blank cap — so such a line never crosses itself off.
    The ledger's amount input now writes `planned` too, but **only while nothing is linked**: with
    transactions on the line the typed figure is a correction to what it cost, not a new budget.
    **Four mirrors, or the strike outlives its reason.** `reverseTxAssignment` un-crosses when the
    reversal is what takes the line back under (unassign, re-point and exclude all share it), keyed
    on the transition rather than on the end state so a line crossed off BY HAND while still under
    its budget survives untouched. `refileAssignmentsToCurrentMode` does both ends itself.
    `crossOffCoveredCosts()` in `finishLoadMonth` is the cost-side twin of `crossOffReceivedIncome`,
    bringing months saved before this rule into line as each is opened.
    **The re-file had to stop reading `item.amount` for this.** That function adjusts amounts by
    ADDITION, not by setting them to the transaction total, so a destination line still holding its
    template estimate reads as over its budget the moment anything arrives — a $45 charge re-filed
    onto a $400 line took it to $445 and crossed it off. `landedOn(key, catId, itemId, skipTxId)`
    sums the assignments instead, which is the same figure every other site compares. Verified: a
    $2,390 rent charge re-filed into November crossed November's Rent and un-crossed December's,
    while the $45 one left Eating out alone.
    Verified across: a full-budget charge (crossed), a part charge then one taking it over
    (outstanding, then crossed), Public Transport and Ballet at their figures (never crossed), a
    line with no budget (never crossed), exclude and unassign (un-crossed), a hand-crossed line
    under budget surviving a reversal, two charges on one line where removing one of two keeps the
    strike, `crossOffCoveredCosts` on open, and both ends of a re-file. Screenshotted: the row
    strikes through and sinks below the outstanding ones, per item 40.

105. **An income line crosses off only once its expected figure has landed.** Reported as "I was
    paid less than my templated amount, yet it auto-crossed off the item". Item 93 crossed income
    off on ANY landing, on the reasoning that the amount is rewritten to what landed so there is no
    partly-paid state. That was wrong: a short pay, or the first of two fortnightly pays against a
    monthly line, is exactly a partly-paid state. Income now follows item 104's rule —
    `incomeReceived(item, landed)` against `incomeBudget(item)`: the line's own `planned` (now set
    by `buildFromTemplate` and by typing an income amount while nothing is linked), falling back to
    the template income line of the same name for months built before income carried `planned`.
    A line with no expected figure at all (e.g. a refund line) still crosses on any landing.
    `unreceivedIncomeNow` uses `max(amount, incomeBudget)`, so the shortfall on an uncrossed line
    reads as still to come — the ledger and the figures agree. If the pay was genuinely just short,
    tick the line by hand: a ticked line counts nothing outstanding. Mirrors updated in
    `reverseTxAssignment` (one test for both kinds now, keyed on the transition so a hand tick
    survives) and both ends of `refileAssignmentsToCurrentMode`.
    **Known consequence**: the smoothing model budgets the pay line at annual ÷ 12, which a 2-pay
    month never reaches, so in those months the line stays uncrossed until ticked by hand.
    Verified: 2900 against 6000 → not crossed, 3100 still to come; a second 3100 → crossed;
    reversing it → un-crossed; a hand-ticked line survives a reversal; a legacy line without
    `planned` uses the template; a no-budget line crosses; a partial cost charge still doesn't.
    Lines already crossed by the old rule are NOT un-crossed on load (that would override hand ticks).

106. **A partly paid line shows `amount / expected`.** Asked for so income reads as partly received
    rather than binary. `partialExpected(catId, item)` returns the expected figure (`incomeBudget`
    for income, `itemBudget` i.e. `planned` for costs) when the line has linked transactions short
    of it and is not ticked; source-synced cost lines are skipped. `partialOfHtml` renders
    `.amt-of` ("/ $6,000", cents dropped when whole) under the amount. Bars were explicitly
    rejected as messy, since most costs are crossed off at once.
    `.amt-wrap.has-of` grows by 12px and gives it back with negative top/bottom margins so the pair
    is centred and the row height is unchanged (measured 43/44 like its neighbours). **Use
    margin-top/-bottom, not the shorthand** — `.amt-wrap.plain` (income rows) relies on
    `margin-left:auto`, and `margin:-6px 0` silently dragged the Pay amount over next to its name.
    **Display only so far**: `monthTotals` still sums `item.amount`, so the Income header
    under-reads a partly paid line. Agreed but not yet built: totals that are partial-aware, and
    a closed month settling a short line's expected figure to what actually arrived.

107. **Totals count partly paid lines properly, and a finished month settles them.** The second
    half of 106. Every total used to be binary — a line counted whole or not at all, off its
    `charged` flag — while `applyTxAmountToItem` overwrites a line's amount with what has landed.
    So a $6,000 pay line with $2,900 in it reported $2,900 expected and $0 received, and a $60
    Coffee line with $35 spent held back the $35 that had already left the balance (a real
    over-hold, not just a reporting gap).
    `lineFigures(catId, item, landed, closed)` → `{expected, paid}` is now the one rule, used by
    `monthTotals` and by the section headers (`outstandingOn`). Ticked → amount/amount. Source-
    synced cost line → amount/0, i.e. the old rule (its amount is a goal its table owns). Nothing
    linked → amount/0. Linked → `max(amount, budget)` / landed, where budget is `incomeBudget` or
    `itemBudget`. Closed period → amount/amount: a short line settles to what arrived.
    `monthTotals(m, key)` gained the month key, since landed totals come from `txAssignments` by
    `monthKey` (`linkedTotalsForMonth`, one pass per call). It defaults to the open month for
    `monthData`; the dashboard, insights and YTD callers pass theirs. **Without a key it falls
    back to the binary rule**, so a new caller for another month must pass one.
    `unreceivedIncomeNow` now just delegates — the separate per-line netting it did (item 92) is
    what `lineFigures` does for every total.
    `settlePartLinesIfPeriodClosed()` in `finishLoadMonth` is the ledger half: on a closed period
    any non-synced line with something linked is crossed off, so the row agrees with the totals
    (the totals agree with or without the write — verified both). Lines with nothing linked are
    left alone. `partialExpected` shows no fraction on a closed period.
    Two knock-ons handled: "Uncross all" now checks the flags directly (paid totals include
    partly paid lines, which have nothing to uncross); and `closeTotalsDiffer` ignores `charged`
    on a finished month, since settling moves it with no edit and item 73 already established
    crossing state cannot move a finished month's figure.
    Verified: Dec with Pay 2,900/6,000, Coffee 35/60, Rent 2,390 paid → income 6,400, received
    2,900, still to come 3,500, cost 2,650, paid 2,425, outstanding 225 (Food header $225, Housing
    $0); a second 3,100 pay crosses Pay with 6,000 received; Nov (closed) with the same short pay
    → Pay and Coffee crossed, Eating out and Mums work (nothing linked) untouched, no fractions,
    and identical totals computed before and after the write.

108. **Typing a line's amount re-judges its cross-off.** Reported as "I corrected a line from 94.99
    to 95 with a linked $95 transaction and it didn't cross out". Cross-off was only ever decided
    when a transaction was attributed (and on month load), never on a hand edit — and with
    transactions linked, a typed amount deliberately did NOT move `planned` (item 104: "a
    correction to what it cost"). So the expected figure stayed at whatever it was and nothing
    re-checked. With the partial display (106/107) a typed amount now reads as "what this line
    should come to", so the ledger's amount `focusout` (after the floor) sets `planned` to it and
    re-runs `budgetUsedUp`/`incomeReceived` against the linked total, toggling through
    `toggleItemCharged` (undo + strike animation + resort) on the transition only: typing it down
    to what landed crosses it; typing it above uncrosses a line that was crossed by the rule; a
    line hand-ticked while still short stays ticked. Otherwise the `/ $X` caption is patched in
    place rather than re-rendering, since focus has usually just moved to the next field.
    Source-synced lines are untouched (the handler already returns early for them).
    **Harness trap**: `inp.blur()` fires no `focusout` when the Browser pane is hidden/unfocused —
    the first run tested nothing. Dispatch `new FocusEvent('focusout',{bubbles:true})` instead.
    Verified: Coffee 94.99 with $95 linked, planned 100 → typed 95 → crossed, planned 95; typed
    120 → uncrossed, "/ $120"; back to 95 → crossed; hand-ticked Eating out ($50 of 200) typed 60
    → still ticked; Pay $2,900 of $6,000 typed 2900 → crossed, nothing still to come.

109. **Exact-amount rules, and a desktop window refreshes when it regains focus.** Two asks.
    (a) "Specify if a transaction is an exact amount which item to always attribute it to",
    confirmed as **that merchant only**. Stored in `tx_rules` under `exactRuleKey(merchantKey,
    amt)` = `"=key|95.00"` — namespaced like the `"!"` block rows (item 48), so no migration.
    `getRuleTargetForTx` checks it before the general rule (the more specific instruction wins),
    and `findRawGuessForTx` defers to either. In the assign dialog a pill under the always-send
    toggle, `Only when it's exactly $95.00`, chooses WHICH rule the control is about.
    **It never moves or rewrites a rule** — the first version moved the written rule onto the
    other key, and switching exact→general silently replaced the merchant's existing general
    rule (PTV → Public trips became PTV → Monthly pass). Both rules can exist at once; only an
    armed-but-unwritten choice carries across a switch. The pill is always visible, since it is
    how you reach an exact rule that does not exist yet; the "Only above" minimum shows only for
    an active general rule. Manage rules lists exact ones as `item — exactly $95.00`.
    Like every rule here, a new one files only UNASSIGNED transactions — one the general rule
    already filed stays put until moved by hand.
    (b) "Up-tab changes often don't show on the Budget tab until a refresh." **Not reproduced on
    one device**: assign, re-assign, confirm guess, exclude, unlink and create-and-assign all
    redraw the ledger, checked by diffing a snapshot of every row/total against a forced
    re-render. The gap found is two devices: item 80 re-reads only on visibilitychange, and a
    desktop window left visible behind others never goes hidden while the phone is used. Window
    `blur` now starts the same 15s clock and `focus` triggers `refreshFromServerOnReturn`, with
    all its guards (appReady, open modal, flush first). Verified: a quick blur/focus does not
    re-read, one past 15s does. If the report recurs on a single device, it is not this.

110. **Assign dialog and Up search polish — four asks in a row.**
    - **Rule refinements only show while "Always send" is on.** The exact-amount pill and "Only
      above" are hidden until the toggle is pressed. For that to work the pill keeps the toggle ON
      across a switch (armed, saved by the line picked below) — otherwise choosing an exact rule
      that does not exist yet would hide the pill just pressed. While on, the label names a
      destination only for a WRITTEN rule, so an armed exact rule reads "applies to the line you
      pick below" rather than claiming the current line.
    - **The Up search box is inline in the actions row** (`.up-search-inline`, reusing
      `.admin-search-inline`), not a `position:fixed` dropdown — the dropdown sat over the first
      transactions, which are what a search is for. Same fix the Manage users search got. On a
      phone it takes its own line under the buttons (`order:10; width:100%`). It is no longer
      relocated to `<body>`, and `closeFixedFloatingPanelsOnScroll` spares its toggle's `.open`.
      **Trap found by testing**: `focus()` on the box while it is still 0px wide made the browser
      scroll `#viewPagerViewport` (overflow-x:hidden is still scrollable programmatically) 457px
      sideways to reveal it, stranding the pager between two tabs. `focus({preventScroll:true})`.
      Any focusable thing that expands inside the pager needs the same.
    - **The month picker is drawn, not a native `<select>`.** `#txAssignMonthBtn` opens
      `#txAssignMonthMenu` (absolute inside `.tx-assign-box`, grouped by year, the month on screen
      marked). The `<select>` is kept, hidden, as the source of truth — the menu sets its value and
      dispatches `change`, so `moveTxsToMonth` and `completeTxAssignment`'s read are untouched.
    - **The item list ends on a row boundary.** `fitTxAssignListToRows()` trims `max-height` to
      the last row that fits whole, run after `.show` and on every re-render while open. **Uses
      offsetTop/offsetHeight, not getBoundingClientRect** — it runs during the modal's scale-in
      animation and rects come back scaled, which cut the last row again (`.tx-assign-list` is
      `position:relative` so it is its rows' offsetParent).
    - **The rule refinements are one segmented control** (asked for as "smarter, more even"):
      `Any amount | Only $X | Above $__`, three equal grid columns inside `#txAssignAlwaysMin`, the
      minimum typed inside its own segment. Any and Above are the same general rule with and
      without a threshold, so moving between them rewrites it via the minimum's `change` handler;
      Only is the separate exact rule and only switches which one is shown
      (`txAssignCurrent.alwaysAbove` carries the Above state, set on open from the rule's
      threshold). "Only", not "Exactly": a segment is ~85px at phone width and
      "Exactly $89.95" clipped. The dialog's heading and month line are centred too.
      The highlight slides: one `.tx-always-seg-thumb` behind the three segments, moved by a
      `--seg-i` custom property set in `renderAlwaysControl`, rather than each segment painting
      its own background. Off under `prefers-reduced-motion`. **Harness note**: with the Browser
      pane unfocused, transitions stall mid-way and positions read wrong — check end positions
      with `transition:none` instead of timing a wait.

111. **Records cards can be removed, and re-added from a quiet link.** A trash button on every
    Records card header (Tech, Groceries, Recurring, MTG, Monthly costs) replaces the old on/off
    switch three of them had — that switch hid its own card when turned off, so it was already a
    one-way remove with no visible way back. Removing is **exactly "Off" in Account settings →
    Tabs & features** (`setFeatureVisState(f, 'neither')`, shared with that control), so the two
    can never disagree: hidden on both platforms, and the `feature_*` flag off where one exists,
    which stops it feeding the template. **Data is kept**; re-adding brings it back intact.
    `+ Add a record type` under the last card (`#recReadd`, rendered only when something is
    removed) lists what is gone and sets it back to Both.
    `recurring` joined `FEATURE_COLUMNS` — before, Off only hid it and the in-session flag was
    never saved, so it went back to syncing on the next load. MTG has no column and feeds nothing,
    so `featureFlags.mtg` is always true on load and removal is purely `platform_hidden`.
    Also: the assign dialog's "Always" toggle and its three options join into one card while on
    (shared gold border and tint), and sit closer to the search box.

112. **A finished month's card says whether the goal was met.** On a closed period the balance no
    longer counts towards (`isClosedPeriod && !applyBalanceToTotal`, so an unclosed month still
    being settled is untouched), with a goal set, the green card's big figure becomes the month's
    OWN goal — i.e. what it was at the time — labelled "Goal met"; or red "Goal missed" with what
    it reached and "$X short of $Y". Placed last in `updateSummary` so it overrides every branch.
    **A recorded close is the authority**: a goal sent AT the close (never ticked "sent") reads
    `-goal` from the month's own figures once everything is crossed off. The goal is the close's
    first claim (`sweepDestinations`), so what it got is `min(goal, rec.amount)`, or all of it
    when `breakdown.goalAlreadyTransferred`. **Not the record's `destinations`** — that field is
    built in `commitMonthClose` but is NOT one of the columns `db.saveMonthClose` stores, so it
    is gone after a reload (same shape as item 97's stale fields). Without a record, the "sent"
    tick and the month's own figures decide.

113. **A close's receipt lines are stored now.** `destinations`, `transfers` and
    `staysInSpending` were built by `commitMonthClose` but have no columns, and
    `db.saveMonthClose` only writes named columns — so the receipt's "Sent: House $X · Misc $Y"
    line existed only until the next load. They now ride inside `breakdown` (jsonb, no migration)
    and `loadMonthCloses` lifts them back out, so a loaded record has the same shape as a fresh
    one. **Closes recorded before this have nothing to recover** — those fields were never
    written. Verified against a fake table that keeps only the real columns.

114. **"mark sent" disappears once a month has a recorded close** (`!latestCloseFor(key)` on
    `#goalSentBtn`). The money has moved and the record says where; ticking it afterwards would
    only change what the card reports. Deleting the close brings the button back.

115. **The balance bar hides wherever the balance does not count**, on desktop too
    (`.balance-bar:not(.current-period){display:none}`, no longer inside the phone media query).
    Desktop used to keep it with a "Not counted — this month is closed" caption, which still read
    as relevant. It still shows on a finished month that is not yet closed, since the balance
    counts there (item 79). Also: "Uncross all" is a centred `--gold-bg` chip, not an underlined link.

116. **Strike-throughs stopped ~65px in, whatever the name's length.** `updateStrikeWidth` caps
    the line at the name input's visible width, and the input sits at its default 80px
    (`--item-name-w` unset) until `updateItemNameWidthFor` sizes it to the text. Every
    `updateAll…` sequence runs the strike pass FIRST, so a line measured then stayed capped at the
    80px box after the box grew. `updateItemNameWidthFor` now re-measures the strike of a crossed-
    off ledger row right after setting its width. Reproduced by clearing `--item-name-w` and
    re-measuring: lines stuck at 67px, then full length after the resize.
    The line's START is measured too (`--strike-left` = input `offsetLeft` + its padding − 1),
    replacing a fixed 14px/22px that began several pixels before the first letter at both
    breakpoints. 1px overhang each end.

117. **Removing a Records card archives it; adding one back starts blank.** Supersedes item 111's
    "data is kept in place". The bin now snapshots the card's whole in-app state into
    `record_archives` (migration run 2026-12-11 and verified from here: all five columns `200`, an
    invented column `400`, anonymous insert refused `42501` like `month_closes`; the owner policy
    itself confirmed by the user's `pg_policies` query), clears the live table, and
    hides the card (still item 111's `setFeatureVisState(f,'neither')`). `+ Add a record type`
    brings it back empty; `Archived (n)` beside it lists every snapshot with a Restore button.
    `RECORD_DATA` holds get/set/blank/count per card — `set` is exactly what `undo()` does for that
    card, so a restore re-renders and saves like any edit.
    **Ordering is the safety property**: the archive insert is awaited and confirmed BEFORE the
    live table is cleared (those tables are delete-then-insert, so the other way round loses the
    data if the archive write fails). A restore puts the data back first and deletes the archive
    row second, so a failure leaves a duplicate, never nothing. Restoring over a card that has
    data archives that data first (a swap). With the table missing, a card holding data refuses
    to be removed at all; an empty card just hides.
    A card removed under item 111 still has its old data live, so adding it back archives that
    first. **The seeded "Public Transport $20" monthly cost is gone** — it would have refilled a
    blank Monthly costs card on every load.
    Verified with a fake table: archive → blank → add → swap-restore → archive table holds the
    swapped-out row; an RLS-refused archive and a missing table both leave the card untouched.

118. **A .99 figure counts as the next whole dollar when deciding cross-off.** `settleFigure()` /
    `coversBudget(landed, budget)` replace the bare `landed >= b - 0.005` in `budgetUsedUp`,
    `incomeReceived` and `partialExpected`, so all three agree. Both sides are rounded: a $94.99
    charge settles a $95 line and a $95 charge settles a $94.99 one. **Only .99** — $94.50 against
    $95 is still a shortfall and still shows `/ $95`. Totals are untouched; this only decides
    whether a line is paid.

119. **"Only $X" never saved on an already-assigned transaction.** Reported as "it's not
    remembering my exact amount — it just sets it to any amount". Pressing Always saves the
    GENERAL rule there and then (item 100), but pressing Only after it only armed the exact rule
    for "the line you pick below" — and on a transaction already attributed there is no line left
    to pick, so closing the dialog dropped it and the general rule was all that remained. Switching
    kind now saves the chosen kind against `currentAssignedTarget()` immediately, and removes the
    other kind **only if this dialog created it** (`txAssignCurrent.rulesAtOpen`) — the general
    rule the toggle press wrote as a side effect goes, a rule that existed before is left alone
    (item 109: both may coexist). With nothing attributed yet it still arms, as before.
    Verified: toggle → Only leaves just `=steam__out|89.95`, reopening shows Only selected; a
    pre-existing general rule to another line survives choosing Only.

120. **A category folds itself once every line in it is crossed off** (Income too).
    `isCatFolded(catId, items)` holds the state in `catFoldState`, keyed month + category, and
    re-decides it **only when "all crossed off" changes**: becoming done folds, stopping being done
    opens. So a finished category opened by hand stays open through re-renders, and a manual fold
    now survives `renderGroups` as well (it used to be lost, since the class lived only on the
    element). Blank lines (no name, no amount) are ignored, so "+ add line" in a finished category
    doesn't disturb it. The fold is applied in `rerenderCategoryRows`, i.e. after the strike-through
    has drawn, not on the click. In memory only: a reload folds whatever is finished again.

121. **One close record per month** (asked for directly; supersedes the append-only rule of items 56
    and 88). With a record present the panel's button is "Replace record", and the panel and bar show
    only the newest. A replace **upserts onto the existing row's id**, so it is one atomic write and
    no failure leaves the month with neither record; the confirm names both figures, because the new
    one is worked out from the balance NOW, which after the sweep is nothing like the original.
    Months closed under the old rule can still hold several rows: `db.deleteMonthCloses(monthKey,
    exceptId)` works by month, so a delete clears them all (by id, an older one would reappear) and
    a replace drops the extras. Nothing is cleaned up on load. No unique index on the table — the
    app enforces it, and two devices closing at once just means the newest shows.

122. **View record shows the record and nothing live.** `renderMonthClosePanel()` returns early when
    the month has a close: `monthCloseRecordHtml()` draws the stored figure, its terms, "Where it
    went" and the warnings it was closed with, with Delete and Replace under it. No live figure,
    checks or saver pickers, since those describe a transfer already made, and opening it no longer
    offers to cross items off. Deleting the record brings the live closing panel back. Everything is
    read from the stored record, so closes from before item 113 have no "Where it went" section.

123. **A close record is altered by hand, not replaced.** The options are Delete and Alter;
    "Replace record" (items 121/122) is gone, because it re-derived the figure from today's balance,
    which after the sweep is meaningless. `commitMonthClose` now refuses a month that has a record,
    so re-closing means deleting first. Alter (`monthCloseEditing`, `monthCloseRecordHtml(r, true)`)
    draws the same layout with every stored figure as an input and upserts onto the same id, keeping
    `closedAt`. A close with no stored destinations (before item 113) offers the goal and misc savers
    at 0, so its "Where it went" can be filled in. Savers not adding up to the total is said, not
    enforced. A failed save leaves the typed values in place.
    `breakdown.alteredAt` marks it ("Altered by hand …") and stops `closeRecordEdited` quoting a
    "would now give" figure: an altered amount is no longer the result of the sum that replays.
    The alter view is laid out as a form (`#monthCloseBody.mc-editing`): labels left, equal-width
    boxes right with the sign and $ inside them, one shared right edge across both sections.

124. **A closed month's lines say what changed since the close.** Asked for because moving receipts
    between months later would otherwise lose the reason a transfer was the size it was. The close
    is the frozen side, the month is the live side, and the difference is drawn ON the line.
    - `monthCloseSnapshot` now stores item ids and each line's receipts (`txs`), inside the
      `snapshot` jsonb, so no migration. `matchCloseLines(rec, m)` pairs frozen and live lines by
      id, then category + name, then name alone (closes before this have names only).
    - Budget tab: a moved line gets a gold edge and a `+$32.20` / `−$84.20` under its amount
      (`.amt-was`, sharing `.amt-of`'s slot; green = good for the month, not "up"). Tapping it opens
      the record at that line. A deleted line leaves a ghost row (`closeRemovedLines`), so category
      rows must be drawn with `catRowsHtml(cat)`. A changed category does not auto-fold.
    - Record: the figure as a sum (`closeSumHtml`; "Carried in and other months" is the remainder
      the month's own lines don't explain), then `closePortraitHtml`: the lines at close, changed
      ones open with the receipts that left, where they went, and those that arrived.
    - Alter only edits the total and where it went. Balance and kept-back figures are locked: they
      are the explanation of the transfer.
    - **Older closes get receipts only when "Add transactions" is pressed** (`addCloseReceipts`),
      and only on lines still matching their saved spend. Never automatic: it writes to a record.
    - `settledToReceipts`: once a period is closed, a source-synced line's amount follows receipts
      moved on or off it straight away. It used to wait for the month to be reopened, so moving a
      Groceries receipt showed no change.
    `closeTotalsDiffer`, `closeFigureNow` and `closeRecordEdited` are gone; the bar counts changed
    lines instead of quoting a "would now be" figure.
    **Harness trap**: the old stub's `saveMonth` was a no-op, so a reopened month came back with its
    original amounts and looked like an app bug.

125. **The closed month itself tells the story; the record has no list.** Item 124's
    `closePortraitHtml` was rejected ("I don't want a list, I want the actual month's UI to tell the
    full story") and is gone. The record keeps the sum, where it went, the warnings and Delete/Alter.
    In a month WITH a record, the Budget tab now does the rest:
    - Section headers and the Income/Costs card show what each came to, with the change since the
      close underneath (`sectionTotalHtml`), instead of what is outstanding, which is $0 everywhere
      in a finished month. Months without a record are unchanged.
    - The close bar carries the sum at closing (`closeStripHtml`, sharing `closeSumParts` with the
      record): carried in + income − costs − goal = balance − kept back. Six cells, 3 columns on a
      phone; the result is the figure in the bar's first line.
    - A line's change mark opens its ordinary transactions panel, which now also holds receipts that
      have left (struck through, saying where to) and tags ones that arrived (saying where from).
    - A deleted category leaves a dashed block (`removedCategoriesHtml`).
    Anything that adds or removes a record must call `renderLedger()`, since the headers change
    meaning with it.

126. **The record popup is gone; a closed month explains itself.** `closeBarHtml` draws the whole
    record in `#monthCloseBar`: two columns (stacked on a phone), how the balance came about and what
    was kept back from it, then what was sent. Supersedes item 125's six-cell strip and item 122's
    record view. The first line folds it, remembered in `localStorage.closeSumFolded`.
    Add transactions / Alter / Delete are quiet text actions beneath. Alter edits in place, and
    `monthCloseEditing` holds the record's ID; `renderMonthCloseBar` runs on every `updateSummary`, so
    it returns early while inputs are open or a half-typed amount would be lost.
    `#monthCloseOverlay` is now only for months NOT yet closed; with a record,
    `renderMonthClosePanel` just hides it, which is also what closes it after a successful close.
    The remainder line reads "Money out not on a line here" when negative: on the real November it is
    −$5,172.76, i.e. more left the account than the month's lines account for.

127. **The close strip fills its width: one proportional bar, figures beneath.** Supersedes item
    126's two narrow centred columns, which left most of a wide screen empty. `.cv-bar` splits the
    month's money to scale; colour is by KIND (costs blue, saved green, kept back `--kept` amber,
    unexplained grey), so the three kept-back pieces share one. `cell()` in `closeBarHtml` emits a
    figure and its bar piece together, tied by `data-k` so hovering either dims the rest; a new kind
    needs its line in that `:has()` list. Layout is by CONTAINER query: one row over 1250px, two rows
    under it, label/amount rows under 620px. On a phone the actions drop below the Alter boxes.
    `fitMiniTotals()` drops the cents from the Income/Costs card only when the figure would be cut
    off, re-measured by a ResizeObserver.

128. **Close strip: one colour per piece, centred, folded by default.** Supersedes item 127's colour
    by kind: asked for no grey and no shared colours, so each of the eight pieces has its own
    `--cv-*` token, the same in both themes. The set was searched for, not picked by eye: neighbours
    stay apart for colour-blind viewing and no two look alike in normal vision (the first hand-picked
    set failed both). Re-check the whole set before changing or adding one. Three are just under 3:1
    on white, which is fine only because every piece is also labelled with its figure.
    Everything is centred except the phone layout's label/amount rows. Open state is
    `localStorage.closeSumOpen`, a new key so the old default's stored value doesn't keep it open.

129. **Uncrossing shows its full effect at once, and can't contradict the figures.** Reported as
    "uncross all only shows after a refresh". `uncrossAllItems` only stripped the row class, so order
    and `/ $X` captions were stale; it calls `renderLedger()` now. The bigger half: a line its
    transactions already cover is never counted as outstanding and is crossed off again on load, so
    uncrossing it moved no figure and silently undid itself. `paidByTransactions()` is now the one
    test, used by the load pass (`crossOffPaidLines`, replacing three functions), Uncross all (skips
    them and says how many) and a click on the row (refused with the reason; unlink the transaction
    or raise the amount to reopen it). The Uncross all button hides when nothing would change,
    including any month with a recorded close.
    `loadMonthsBatch` overlays the open month while `monthDirty`, so the Dashboard no longer shows
    the copy from before an edit still inside its save debounce.
    **To test for staleness**: snapshot the ledger after the action, again after `renderLedger()`,
    and again after `finishLoadMonth()`. All three must match.

130. **A line uncrossed by hand stays uncrossed, and the figures follow.** Reverses half of item 129,
    which refused to uncross a line its transactions pay for and hid Uncross all in a closed month;
    both were rejected ("button hidden despite items it should change being crossed"). `uncrossLine()`
    sets `item.uncrossed` (in the month's JSONB, no migration) where something would otherwise count
    the line as paid. The load pass skips it, `lineFigures` counts it as wholly outstanding, and a
    month with a recorded close takes it OFF the Income/Costs and section totals (`reopenedOff`),
    since those say what the month came to. It means nothing while the line is crossed off.
    **Known consequence**: in the open month, uncrossing a line already paid from the account lowers
    the left-over figure by money that has already gone. That is what the user is telling the app.
131. **Close strip: chips, no arrow, always starts folded.** Add transactions / Alter / Delete are
    chips like Uncross all. The chevron is gone: folded, a 132px miniature of the proportional bar
    sits centred under the heading and grows into the full one when opened (`.cv-bar.mini`, with
    `.grow`/`.shrink` added only on the press, because the strip redraws on every edit). The open
    bar closes it too. `closeSumOpen` is in memory and reset by `switchToMonth`, replacing item
    128's localStorage key.
132. **Strike-throughs ~10px short of the last letters.** Seen in the user's screenshot, NOT
    reproduced in the harness at 375 to 2200px. The shortfall was the same on every name, which fits
    a line capped to a name box that had not reached its final width. `strikeBoxObserver` re-measures
    a crossed-off row whenever its name box resizes. If it comes back, that theory was wrong.

133. **In a closed month, Income and Costs are the plain sum of the lines, crossed off or not.**
    Reverses item 130's `reopenedOff`. It added an uncrossed line at its PLANNED figure and took it
    off at its actual one, leaving a meaningless remainder ($2,849.46 beside lines adding to
    $14,822.01); and even done right, $0 above a list of amounts reads as broken. `lineFigures` also
    uses the actual amount for an uncrossed line once the period is over. Harness data where
    `planned === amount` cannot show this: seed lines where they differ.
134. **The closed strip's "there is more inside" cue is a stack of card edges** (`::before`/`::after`
    under `.month-close-bar.closed`, `--stack-edge`), replacing item 131's miniature bar, which the
    user liked as an idea but asked to see something else. Opening deals the contents in
    (`.close-deal`), added only on the press.
135. **`strikeBoxObserver` (item 132) sets the line's LENGTH only.** It also fires while a row is
    sliding after being crossed off, when its height measures 8px out, so the strike landed above
    the letters until the next render.

136. **Add transactions, Alter and Delete on a close can be undone** (`pushUndo('close', …)`, pushed
    only once the change has saved). `undoClose` writes the month's old rows back before touching
    memory, goes back on the stack if that fails, and is chained so two quick undos land in order.
    Closing a month again drops its earlier close entries, or an undo would put the old record over
    the new one. The stack is in memory, so a reload ends it.
    Found while testing: the close's Delete used `data-mc-del`, which Monthly costs rows also use,
    so each press ran both handlers and left a do-nothing undo entry. It is `data-close-del` now.
    **Check an attribute is unused before giving it a document-level handler.**
137. **The closed strip opens with a pull-down tab** (`.close-tab`, hanging off the bottom edge),
    replacing item 134's card stack, again liked but asked to see something else. Tried so far:
    chevron, mini bar, card stack. `rollClose` animates `.close-roll`'s height on the press only, and
    closing delays the redraw until the roll-up has finished.

138. **Crossing off ends once a finished month has a close** (asked for directly; supersedes what
    items 129, 130 and 133 say about uncrossing in a closed month). `crossingEnded(key)` = period
    over AND a close recorded. Then rows draw uncrossed (`showsCrossed`), clicking one does nothing,
    Uncross all is hidden, categories no longer fold themselves, and `lineFigures` counts every line
    as settled whatever its flags say. **The stored `charged`/`uncrossed` flags are left alone**, so
    deleting the close, or undoing that, gives back the right state with nothing to restore. Read
    `showsCrossed(i)`, not `i.charged`, for anything about how a row looks.
    A month closed early keeps its ticks until it ends, since its unpaid lines still count.
139. **The pull-down tab is faint at rest** (item 137's was "a little distracting"): 44x8 in the
    strip's own border colour, with the grip line only on hover. Its tap area is much larger.

140. **"N lines changed since" is a button** (`toggleOnlyChanged`): it fades everything that hasn't
    moved since the close (`.only-changed` on `#view-ledger`, reapplied by `updateSummary`), opens
    any folded category holding a changed line, and scrolls to the first if none is in view. In
    memory, reset by `switchToMonth`, and it ends itself when nothing is changed any more.
141. **Up/down price arrows show only once a period is over** (`priceChangeHtml`), since a running
    month holds only part of its spending. Insights still uses `getPriceChangeIndicator` directly.
142. **The close strip's cue is a short line either side of the heading** (`.close-ray`) that sweeps
    outward as it opens. Replaces the pull-down tab (items 137, 139). Tried and dropped so far:
    chevron, mini bar, card stack, pull-down tab. Two traps: each ray grows to .5, not 1, because two
    reaching a combined 1 early ends the sweep in ~70ms; and the strip is laid out already open, so
    the reset to closed must be made with transitions off.
143. **The balance is shown as part of the month's income.** The bar's full width is exactly the money
    in, and its last slice (`.cv-left`, sized by the BALANCE) holds the kept-back pieces, scaled to
    fit inside it, since they can come to more than there is. A green bracket, green figures and "20%
    of income" tie it to Income ("of money in" when some was carried in). Presentation only: the
    balance is what remains of the income, so adding it to the Income total would count it twice.

144. **The close strip's balance is boxed with the parts that make it up, as a sum**: `Balance left =
    a + b + c + Safe to transfer` (or `Short −x`). The parts are POSITIVE: as `−$80` they read as more
    deductions, and the user took the balance for a separate item. They add up exactly, shortfall
    included. The "20% of income" line from item 143 is gone. What was sent is a third group.
    **Alter slides**: `redrawCloseEdit` grows the sent group's flex share from nothing, so the figures
    beside it move over (`resizeCloseSent`); Cancel and Save reverse it. Stacked layouts roll the
    height instead.
145. **A section header shows its change since the close only when folded** (CSS on `.close-delta`).
    Open, it repeated its lines' own changes and read as another item.

146. **Months are kept in memory, so changing month draws at once.** `loadEverything` reads every month
    in one request into `monthCache` (JSON per key, so a caller can't edit the kept copy).
    `switchToMonth` draws from it, then re-reads in the background (unless read in the last 15s) and
    redraws only if the server differs and nothing has been touched. Measured on 18 months / 1,944
    assignments at 150ms a round trip: month change ~700ms → ~100ms, start-up 2.3s → 0.66s.
    - **Every whole-month write goes through `putMonth`**: queued in order, from a copy taken at call
      time, kept in `pendingMonthSaves` until confirmed. The stash carries all of those, not just the
      open month. Never call `db.saveMonth` directly, or the cache goes stale.
    - A month merely visited is written only if opening it changed something, and only once the server
      copy has been compared, or a stale copy would overwrite the other device.
    - Half the old cost was layout: row measuring read and wrote in turn. `measureThenApply` reads all
      rows first. `withRenderMemo` holds per-draw lookups (transactions by item, close lines).
    - The splash lifts once the Budget tab is drawn; Up fills in after. The two start-up dialogs still
      wait for Up. Assignment pages load in parallel, using last time's count as the guess.

147. **Every `<select>` opens a drawn list on a mouse** (`openPick`/`pickMenu`), via one document-level
    `mousedown`/`keydown` in capture. The select stays the source of truth and still fires `change`
    (only `change`: the Recurring table's `input` handler would parse the value as a number). Phones keep
    their own picker. A select's own rule must set `background-color`, not `background`, or it wipes the
    chevron. Recurring's "Last charged" shares the Tech date panel through `pdateTarget(id)`.
148. **Records cards have a colour, icon, item count and live figure** (`renderRecHeads`, called from each
    card's totals function). Colours are the `--cv-*` tokens, keyed by `data-rec`. Every table column but
    the name is centred by CSS; don't put alignment inline on a `<th>`.
    **Archived sections are a visible list** under the cards (`#recArchivedList`), with Bring back. It
    also lists a card that is switched off but still holds live data, which comes back by being shown,
    not restored. "+ Add a record type" is still the blank start.
149. **Up tab**: an Uncategorised button (`upUnassignedOnly`, same test as the close's checks, so a guess
    counts as uncategorised); the updated time sits under the Spending balance. The closed search box is
    0px wide but still a flex item, so it needs a negative margin or it doubles the gap.
    **Template tab**: title line, then card / Income and Costs / default goal with a bar of where a
    month's income goes (`renderTemplateSplit`). The closed-month strip is as tall as the balance bar.
150. **The close strip's balance group is a faint neutral panel**, not the green outlined box of item 144
    ("a bit much"). Only the balance figure stays green; the `=` and `+` are faint.
151. **The Up list never shows part of a row** (desktop). Rows and pay-cycle headers are one fixed height
    (`--up-row-h`), `sizeUpTxList` rounds the list down to a whole number of them, and scroll snap
    settles on an edge. Anything added to the list as a direct child must be that height too, or the
    bottom edge drifts off. Records table fields no longer fill their cell on hover (the number takes
    the colour), and the Template's goal field is as wide as its number so it centres in its pill.
152. **Records sections can be renamed** (pencil beside the title; blank restores the default). Names live
    in `platform_hidden.recordNames`, since that jsonb column already exists and a new one would need a
    migration. Use `recordLabel(f)`, never `FEATURE_LABELS[f]`, for anything shown. Display only:
    `tplSourceFor` still matches template lines by the lines' own names.
153. **Four ways the app could uncross lines or drop links by itself, all reproduced and fixed.**
    Reported as "you uncrossed a bunch of my December items and de-linked them". **Which one hit the
    live data is NOT known, and that data has NOT been repaired yet.**
    - A stash left by a device killed mid-save was replayed at its next open, however much later, as a
      whole old month plus every link. It now carries what it was based on (`base`) and only applies
      where the server still holds that. Otherwise it is kept in `localStorage.pendingSaveNotApplied`,
      as are old-format (v1) stashes. **Either may help with recovery.**
    - A failed read on return passed for an empty one (`.catch(() => ({}))`), and the next save deleted
      every link. Reads go through `readOrFail`/`readIfThere`; a failed load changes nothing.
    - Anything edited while a refresh was running was overwritten (`unlessEdited`, `localEdits`).
    - Undo after picking up the other device's work took that work out too; the stack is cleared then.
    `saveTxAssignments` sends only changed links (`serverTx`). **Still open**: a month is saved whole, so
    two devices editing the same month at once can still overwrite each other.
154. **The monthly saver batch has no manual step any more.** The "Link & cross off" banner, its
    highlight and the drag rail are gone (supersedes the banner half of items 43 and 96; only the
    faint line beside a finished run stays). Item 96 filed a transfer once, on first sight, so a line
    that lost its tick or its link afterwards stayed that way. `settleSaverTransfer()` now re-checks
    every batch transfer whenever the Up list draws or a month is opened or created
    (`applyUpToOpenMonth`): it crosses the line off again, and re-links a transfer whose line id is no
    longer in the month, by the name it was linked under.
    - `item.handUncrossed`, set by every uncross, is what it respects. Deliberately NOT `uncrossed`,
      which the December damage may have left on lines nobody uncrossed.
    - A batch transfer with no matching line is still excluded, but marked (`NO_SAVER_LINE` in
      `itemName`, which has a column) so it links once a line matches. An exclusion without the mark may
      have been made by hand and is never touched.
    - (Superseded by item 155: a transfer linked to some other line now crosses that line off.)
    - It never runs while a month is being fetched (`monthOpening`): `settings.currentMonth` already
      names the new month then, and every link would look broken against the old one's lines.
    This only covers saver transfers. Other December receipts still need the recovery in item 153.
155. **A linked saver transfer crosses off whatever line it is linked to**, not only the line its name
    points at; an overflow's destination and a hand-uncrossed line are the exceptions. Reported from
    real data: Holiday and Household saver showed as linked but weren't crossed off. **The live cause is
    NOT confirmed.** Both showed the fallback folder icon, which also fits a link stored under another
    month. Such a link is now labelled on its chip ("Holiday · Nov", `filedElsewhere`). It moves back to
    its own month only if its line is gone from the other one, since it may have been filed there on
    purpose. `december-check.js` (untracked, read-only, pasted into the console) lists every saver
    transfer's real state; ask for its report before guessing again.
156. **December's links were stranded because its lines got new ids.** The evidence: every linked cost,
    Groceries included, drew the fallback folder icon, so no `catId` resolved. Anything that rebuilds a
    month from the template gives every line a new id and leaves it uncrossed, which is exactly
    "uncrossed and de-linked". Which route did it live is NOT known; both found are closed:
    - "Replace with my template" left the links behind. They follow now.
    - A device whose memory predated the month offered the empty-state buttons, and pressing one
      replaced the other device's month. `startMonth()` reads the server first, and refuses if it can't.
    `relinkBrokenLinks()` (start of `autoApplyTxRules`, so every Up draw and month open) puts each
    stranded link back where exactly ONE line has its name, and says how many. Amounts and crossing
    then follow the ordinary rules, so source-synced lines (Groceries, Monthly costs) still don't cross
    off. With no line, or several, the chip reads "Dota plus · no line", counts as uncategorised, and is
    never recreated silently. Skipped once a finished month has a close.
    `assignment.itemName` is what makes this possible: keep it stored.
    The chip's icon now falls back to the line's name, so a folder no longer just means "another month
    is on screen".
157. **"Remove unused lines"** (Budget tab's gear menu). Reported as December projecting costs never put
    there, e.g. Uber. The likely source is "Duplicate <last month>" (`duplicateMonth`), which copies
    every line, one-offs included, with its amount and uncrossed, which also gives new ids (item 156);
    a template holding Uber would do it too. Neither is confirmed on the live data. The list is lines
    with no receipt and not crossed off; those missing from the template come ticked, the rest
    unticked. Nothing goes without being chosen, it is one undo, and a line that gained a receipt while
    the list was open is kept. A category it empties goes too, unless the template has it.
158. **The closing panel is one line per item** ("huge blocks of text that is tough to ingest").
    Supersedes the tiles, icons, chips and centring of items 81-83. Order: the figure, only the checks
    that need something ("Check first"), where it goes with a proportional bar, then the sum. Each
    explanation is folded inside the line it explains (`<details>`); passing checks with no line of
    their own share "N other checks fine". The whole panel fits a 375x812 screen: keep it that way.
    - A check's `short` is the panel row and has to fit beside a button at 375; `text` is the sentence
      the record stores. A new check needs both if `text` is long.
    - A passing check only joins a term if `why('key')` names it; otherwise it lands in the shared fold.
    - Deductions are in ordinary ink. Red is for things to act on only.
    - Groceries is never asked for a charge day: it trickles out by nature.
159. **The goal always goes to House and the leftover always to the misc saver** (user's decision), so
    the closing panel states them instead of offering pickers. A picker appears only if one of the two
    stored saver ids is unset or no longer matches an Up account. Don't bring the pickers back.
160. **Closing panel: only lines with something to explain open up.** The balance ("Live spending
    balance", or just "Spending balance" when typed or remembered), "Income yet to arrive" and "Costs
    still to pay" are plain rows. The two kept-back lines open to a small table: a check's `rows`
    (`{label, sub, value}`) plus `notes`. The runway's rows add up to its figure exactly, so a new term
    in `spendRunwayInfo` needs a row too. Section headings are centred.
161. **Kept-back details are in one quiet style, and every `.mc-fold` slides.** Item 160's table was
    still "busy": the date tag, bright values and grey footnote are gone, along with the daily rate, the
    auto-transfer total and the marked-pay-line note. Only "paid from its saver" survives as a note. The
    slide is one document click handler animating the `<details>` height, ended by a timer; a press
    part-way turns round, and reduced motion gets the native open/close.
162. **"Kept for smaller months" opens to phrases, not a table**: "Tops up January to March", "Extra pay
    in April". The year appears only from 12 months ahead, where a month name alone is ambiguous.
163. **"Where it goes" is three fixed columns**: what it is (Goal, Leftover, Stays put), where it goes,
    how much. A grey tag after the saver's name started at a different place on every row.
164. **Opening a dropdown never resizes the closing panel.** The first press fixes the box at its current
    height (`renderMonthClosePanel` clears it), the content scrolls inside with no visible scrollbar and
    follows the slide, and `.mc-foot` keeps the Record button pinned. Pressing anywhere in an open
    `.mc-fold` closes it, except on a button or while text is selected.
165. **The closing panel no longer asks to cross lines off when it opens** (supersedes item 81a). A
    finished month with uncrossed costs gets a warning instead, "2 not crossed off", with a Cross off
    button (`crossOffRemaining`, costs only, one undo). It used to be a passing check. A running month
    gets no warning: those are just "Costs still to pay".
166. **Budget groups: open ones on top, folded ones under them, both columns about as tall as each
    other** (`arrangedGroups`). Drawn that way only: stored order and `col` are untouched, and with
    nothing folded it IS the stored order. On one column, all open groups come before all folded.
    - A dragged group gets `cat.pin = {one|two: [col, at]}` and is worked around from then on, finished or
      not. Per layout, so a move on the phone doesn't carry to the desktop. Not carried to a new month;
      "Restore template order" clears it.
    - `low` in `catFoldState` decides sinking, not `folded`: a finished group opened for a look stays put.
    - Nothing moves while a field inside a group has focus (`focusout` retries), during a drag, or
      because a line was added (the signature ignores line counts).
    - Balancing moves as few groups as it can, starting from the columns on screen. A first version
      started from the stored columns and sent half the groups across after one drag.
167. **Closing panel warnings are a few words, centred.** Don't write explanations into `detail`.
168. **Assign search falls back to the template.** When no line in the open month matches, matching
    template lines show, each tinted with its own "Template" tag (`data-tpl-line`) and no heading.
    Picking one (`assignToTemplateLine`) puts the line back in the month, and its category if that is
    missing, with the template's budget, then assigns as usual, so it only crosses off once that budget
    is covered. All one undo.
169. **Every open screen updates when another one saves.** Reported as "when I assign an item, I want
    that reflected in the budget tab immediately". Every route redraws the ledger on the SAME screen;
    the gap was a second device or window, which only re-read after 15s away (items 80, 109). A save now
    sends an empty Supabase Realtime broadcast on `budget-<userId>` (no SQL or policy needed) and other
    screens re-read through `refreshFromServerOnReturn(true)`. Takes ~0.2s.
    - `announceChange` waits until nothing is left to save. A link and the amount it changes are separate
      writes, and a screen reading between them could save the half-change back.
    - It only announces within 15s of a real tap or key press. Screens also save adjustments of their own
      after a read, and two idle ones would otherwise set each other off forever.
    - `pullLiveChange` waits while someone is typing, dragging, altering a close or in a dialog.
    - A new kind of save must go through `writeWithSession` or call `announceChange()`.
    - The one same-screen gap: in a finished month a part-paid line was only crossed off when the month
      was reopened. `applyTxAmountToItem` applies that rule now, and `reverseTxAssignment` mirrors it.
    **Harness trap**: a line named Groceries has its amount reset by its own table, so a changed amount
    on it never shows and looks like a failed refresh.
170. **Up tab**: token and income-source controls sit at the right of the actions row; the Spending
    balance block is gone (the updated time is the refresh button's tooltip, superseding item 149);
    search opens to the right of its icon; "Savers" is a centred title. Those controls use `title`, not
    `data-tip`: the hidden tooltip added 31px of page scroll, the fourth time that has happened.
    **Manage rules**: `.rule-rows` is a whole number of fixed-height rows with scroll snap, no scrollbar,
    and counts in the headings to say there is more.
171. **Price changes need 3 earlier months** (`MIN_PRICE_MONTHS`), in both Biggest price changes and the
    Budget tab arrows. One-offs like a trip were topping the list against a single month.
172. **The Template tab's pay card is a chart with a dashed line at the levelled month**, plus three
    figures. The paragraphs explaining levelling are gone (supersedes the wording in items 65 and 66);
    don't bring them back. Each column draws its own stretch of the line, so it survives the phone's
    two-row layout. The "When does this leave?" panel is centred, with plain day numbers.
173. **Uncategorised and Incoming only load the whole chosen timeframe**, as search already did
    (`applyUpListFilter`, `upListNarrowed`). Matches show as pages arrive, and "nothing" is only said
    once every page is in. If loading stops early, Load more comes back. A new filter on the Up list
    must go in `upListNarrowed`, or it only covers what happens to be loaded.
174. **Confirm box**: `customConfirm(title, {note, ok, danger})`. A short question, one quiet detail line,
    and a button named for the action. Don't go back to a paragraph with "Continue".
175. **Archiving, removing and bringing back a record section can be undone** (`pushRecordUndo`,
    `undoRecord`, chained with `undoClose`). "+ Add a record type" is gone, superseding items 111, 117
    and 148: an empty section that was removed comes back through Settings.
176. **One edge per Records card.** Tables, fields and the tech fund have no outline of their own; fields
    show a fill instead. The savers sit on their own `--surface` panel, 26px below Load more.
177. **A drag out of a box no longer closes it.** Letting go outside makes the browser send a click to the
    backdrop. One `pressedOn` check on `window` covers every `.modal-overlay` and any text field, so new
    boxes need nothing of their own. **Test with a real drag and log where the press landed**: with an
    emulated viewport the pane's coordinates were off and missed the field.
178. **A cost line with no budget crosses off as soon as a transaction lands on it** (`budgetUsedUp`),
    superseding item 104's "never crosses itself off". Asked for because of "Excess take out": assigning
    to it means it has been paid. Lines with a budget still wait until it is covered. Lines already
    sitting uncrossed are put right when their month is opened; one uncrossed by hand stays so.
179. **Pop-up boxes are centred on the content, not the window** (`.modal-overlay` has the sidebar's 210px
    as left padding above 680px).
180. **A line uncrossed by hand only counts as wholly unpaid while its transactions cover it**
    (`lineFigures`, narrowing item 130). ANZ showed "2454.93 / $5,280.17" while the totals counted all
    $5,280.17 as still to come, so the pay already in the balance was added twice and the closing figure
    was $2,454.93 too high. Found from a screenshot: check the row's fraction against the totals.
181. **Folding a group and re-ordering the groups are one movement** (`animateGroupChange`), replacing
    fold, wait 240ms, then slide. The body's height and every group's slide run on the same clock
    (`GROUP_MOVE`), so nothing is moved twice. It starts from what is on screen, so pressing another
    group part-way carries on instead of jumping, and the page follows a group opened from low down.
    Only the focusout route still waits. **To test**: pause the `group-move` animations and set
    `currentTime`, rather than timing a wait.
182. **Two devices must reach the same figures from the same data.** Reported as "my phone's figures
    disagree with my computer's". Reproduced on one shared budget: $1,228.46 on one, $1,793.08 on the
    other. Which of these the live devices hit is NOT confirmed. All four are closed:
    - The pay schedule started from pays in this device's loaded transactions and its own `payDates`
      cache. `sharedPays()` reads them from `txAssignments` instead; local ones count only while no pay
      has been filed. The `$` line takes over once the income source goes quiet (1.5 pay cycles),
      narrowing item 84's "source always wins".
    - The 30s poll updated the balance but not the transactions behind it, so a purchase was gone from
      the account AND still to pay. `checkBank()` changes both together, and re-reads the budget before
      filing, because filing saves the whole month.
    - Saver balances, the date and the days-left share of Groceries only moved on a reload.
    - A phone resumed from memory kept running old code. `reloadIfNewVersion()` compares ETags and
      reloads when nothing is unsaved, open or being typed, once per version.
    `upTransactions` now always holds everything since the start of last month (`upRecent`), whatever
    the Up tab shows. Assign to it only through `mergeUpTx`; `inUpTimeframe` keeps extras off the list.
    **Rule**: a figure must never depend on localStorage or on what a device happens to have loaded.
183. **The kept-back amount counts every cost of the coming month** (`spendRunwayInfo`, `comingMonthLines`,
    `datedCharges`; supersedes the template-only, first-pay-only sums of items 78, 101 and 102). It missed:
    - Lines that exist only in the coming month. Once that month is made, its own lines are used and
      anything already paid drops out; until then, the template.
    - Recurring and monthly costs in Records with no budget line (noted as "Includes X from Records").
    - Every charge but the first of a cost that falls several times in a month.
    - Charges AFTER the first pay that are bigger than that pay. The month is walked day by day against its
      pays; the extra is "Later costs above your pay", less what the levelling reserve already holds.
    - The standing orders to savers on the 1st, while they haven't left yet (`saverTransfersStillToGo`).
      Mid-month, the Budget card promised that money to Misc.
    A new term here needs a row in the close panel, so the rows still add up to the figure.
184. **Phone and computer do the same things.** Phone rows name the line a transaction is on or guessed for;
    Select picks several at once (Ctrl-click still works); savers reorder after a 350ms hold; the Dashboard
    has its running total and a full-width chart. The Up timeframe and folded Dashboard cards are shared
    through `platform_hidden.view` (`saveSharedView`), applied only when the app opens.
    Different on purpose: group positions per layout, the phone's date headings, Settings as a tab.
185. **The goal ticks itself as sent** (`detectGoalSent`, `goalSentByMonth`) once transfers to the goal saver
    add up to it. A transfer in the first week, or within 3 days of a close being recorded, counts for the
    month before until that month's goal is met. Transfers on a budget line don't count. It never unticks;
    one unticked by hand stays so until a new transfer arrives (`platform_hidden.goalUnticked`).
186. **Phone: content above a Records card or Manage users vanished until a reload.** `overflow:hidden` still
    lets CODE scroll a box, so `scrollIntoView` slid `#viewPagerViewport` and no finger could slide it back.
    It is `overflow:clip` now. If content ever "disappears" again, check that element's `scrollTop` first.
    - The active tab is always centred in the strip (`sizeTabStripEnds` adds blank room at both ends).
    - Every tab opens at its top. They share `.wrap`'s scroll position, so `showNeighboursFromTop` and
      `startTabAtTop` offset the views, or a swipe would jump.
    - Up tab: one row of buttons, no refresh (the 30s bank check covers it), and the search box takes the
      buttons' place so closing it never moves the list. It closes on blur, on a tap outside and on ×; a term
      stays applied with the icon lit. iPhones send no `click` for a tap on plain content, hence `pointerdown`.
187. **Forgot password, and a dark sign-in page with a toggle.** `AUTH_MODES` has login, signup, forgot and
    reset. A reset link is recognised from the address BEFORE `createClient`, which clears it. A theme picked
    on the sign-in page overrides the account's once (`themeChosenAtLogin`).
    **Supabase settings only the user can change** (reset confirmed working for them 2026-12-21; custom SMTP, needed for anyone off the project team, not confirmed): the live address under
    Authentication → URL Configuration, and custom SMTP, since the built-in mail only reaches members of the
    project's team, 2 an hour.
188. **The kept-back dropdown names dated costs that a pay covers**: "Rent, 7 Jan: from your 6 Jan pay."
    (`afterPay` in `spendRunwayInfo`). Rent was counted all along, but with the pay landing the day before
    it nothing was kept back by name, so it looked missed. Wording only: the user was offered keeping the
    full rent back when it falls just after a payday, and chose not to.
189. **Home screen icon**: `apple-touch-icon.png` and `icon-192.png`, the sidebar's coin on its #1C2230,
    named "Budget". Phones need a PNG; the SVG favicon is ignored there. Redraw both if the logo changes.
    No manifest on purpose: it still opens in the browser, so nobody has to sign in again.
190. **How December got uncrossed and de-linked (items 153, 156, 157): November was saved over it.** Read
    from the live rows on 2026-12-26: December's lines share November's line ids and carry its `uncrossed`
    marks, and neither duplicating a month nor the template copies either. The likely route is the old
    `switchToMonth`, which set `settings.currentMonth`, then waited on a read with the OLD month still in
    `monthData`; anything that saved in that gap wrote it under the new key. Item 146 closed that by
    drawing from memory in the same step. **Never put an `await` between changing `settings.currentMonth`
    and replacing `monthData`.** No code changed here.
    A line that is fully paid but open usually has `uncrossed: true`: nothing but a tap, or a new receipt,
    crosses it again. `handUncrossed` beside it means it was uncrossed after 18 Dec.
191. **A line that drops to $0 because its last transaction left is removed** (`dropEmptiedLines`,
    `dropLineIfEmptied`): covers, excludes, unlinking, re-assigning and moving to another month. Lines
    nobody has filled in yet are left alone. While a month is running its template lines stay even at $0:
    merchant rules and covers find their line by name, so without it the next receipt would go unfiled.
    `reverseTxAssignment` only notes the line; anything new that calls it must call `dropEmptiedLines()`
    once finished, before it renders.
192. **Closing panel actions (Review, Cross off) are blue words, not outlined buttons.** The row already
    has an edge, so a second one inside it read as overlapping boxes.
