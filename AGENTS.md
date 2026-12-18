# AGENTS.md — working on CacheBar

Operating guide for AI agents (and humans) changing this repo. It encodes the
architecture rules and the platform facts this tool is built on, with the
evidence for each. Almost everything here was established **empirically**
(2026-08-28 → 2026-08-31, revisited 2026-10-31 for the first public release) by
reading the files the Claude desktop app, Claude Code, and Codex write locally.
None of it is contractual API behavior unless marked so. Expect drift as those
apps evolve; re-verify a fact before building on it. When a fact turns out wrong,
correct it in place and keep what was believed before, marked superseded.

## Architecture rules

1. **`ai-cache-bar.py` is the single source of truth.** All state derivation
   (warmth, TTL tier, titles, budget, calibrations) happens in the Python.
   `Sources/CacheBar/` is a thin viewer that renders `--json` output. Never derive
   state in Swift; the rules must not fork between the app, `--text`,
   `--swiftbar`, and `--notify`. Text the app writes itself (notification bodies)
   must not assume what the script decides per session, such as the TTL tier.
2. **Stdlib-only Python, 3.6 or newer.** The minimum is set by `json.loads` on
   bytes (3.6). `Pythons.vet` in `Python.swift` and the Settings footer must state
   the same minimum as the script. No jq, no mise, no third-party imports at
   runtime. The `#!/usr/bin/python3` shebang serves SwiftBar and launchd, which
   then need the Command Line Tools.
3. **A build is a deploy of both halves.** `packaging/build.sh` bundles
   `ai-cache-bar.py` into `CacheBar.app/Contents/Resources`. The app's script
   lookup (`scriptPath` in `Python.swift`): `CACHEBAR_SCRIPT` → the bundled copy →
   the checkout a `swift build` binary sits in (`<checkout>/.build/…`) →
   `$HOME/.claude/scripts/ai-cache-bar.py`. **After editing the Python, rebuild
   and relaunch the app** (`mise run app`) or it keeps running the old copy.
4. **Never run `/usr/bin/python3` blindly.** Without the Command Line Tools it is
   a stub that opens their install dialog. `Pythons.resolve` order: an explicit
   setting (`--python` → `CACHEBAR_PYTHON` → Settings), which decides alone and is
   reported as unusable rather than replaced; the remembered last find; the
   developer dir's `python3` (`xcode-select -p`, which never prompts); Homebrew
   (`python3`, then `python3.X` newest first), python.org frameworks, MacPorts,
   mise (`$MISE_DATA_DIR`), asdf, pyenv. Each candidate is vetted by a run (10 s
   timeout). With none: `⚠️ no Python` plus the `xcode-select --install` hint,
   and a new search every tick. A Python that fails to launch mid-run is
   forgotten and searched for again.
5. **Failures are visible, data is kept.** Polls run off the main thread, never
   overlap, and are killed after 20 s. A failed poll (exit status, timeout,
   undecodable JSON) shows its reason at the top of the menu and a `?` in the
   title, and keeps the last good data marked "Showing data as of … ago". The
   optional budget fields decode leniently: one bad field blanks itself instead
   of failing the payload.
6. **No chat is clickable.** Rows and chat notifications are information, not
   actions; there is no safe way to open a chat (see Hazards). Do not add links,
   click handlers, or buttons that "open" a session. Clicks that open something
   other than a chat are fine and go through `NoteAction` (`update`: the release
   page; `settings`: the Settings window; `notifications`: CacheBar's page in
   System Settings → Notifications, from the menu's line while notifications are
   off or not allowed yet). Superseded: until 2026-11-27 this rule
   read "Nothing is clickable", which also ruled out the update notification.
7. **Known ≠ estimated, and the UI must say which.** Claude's TTL tier is
   recorded per turn in the transcript → deterministic 🔥/⚠️/❄️ states, exact
   countdowns, notifications. Codex's TTL is a measured estimate → traffic light
   🟢/🟡/🔴, `~` prefixes, the measured odds shown in the uncertain zone, and
   **never** notifications (`ttl_estimate` gates them out in both halves).
   The same goes for Claude Code's own idle compaction: that it *covers* a chat
   (`idle_compact`: 1-hour tier, context at or over the threshold) is known;
   whether it *ran* is not, so cold rows and the cold notification say "unless
   idle compaction ran" and the budget still counts the full rewrite.
8. **Notification shape and delivery.** The chat title is the headline (macOS
   banners give one bold line, ~35 chars; a `"Cache expiring:"` prefix pushes
   real titles out); the state goes in the body. Fire on **transitions only**.
   The app seeds its in-memory maps on the first poll so launch never floods,
   and again on wake and on a Look-back change: polls pause at `willSleep`, and
   `didWake` records what changed while asleep instead of announcing it; a longer
   look-back records the already-cold chats it brings in. In both cases a poll
   that started before the wake or the change never becomes the baseline
   (`seedFrom`). An unlock without sleep only refreshes. The
   CLI keeps `~/.claude/.ai-cache-bar-state.json` and seeds it on its first run
   (no state file yet: record, don't announce). Delivery in the app is a route
   (`Notifier.Route`), decided from `getNotificationSettings` after the
   authorization request and read again every tick, also while `pending` or
   `unanswered`, so a flipped switch needs no restart. Never decide it from the
   request's grant and error alone (facts table). `native`:
   `UNUserNotificationCenter`, when allowed (any signature, from a normal
   folder). `off`: only when macOS has a denial on record
   (`authorizationStatus == .denied`: switched off for CacheBar in System
   Settings, or the prompt declined); respected, so nothing is posted through any
   route, and the menu shows a line that opens CacheBar's page in System
   Settings. `unanswered`: the request came back with no grant, no recorded
   denial and no error; posts are held as while `pending`, and the menu says
   notifications aren't allowed yet, with the same link. `refused`: macOS denies
   this copy the native route; `NSUserNotificationCenter` below macOS 27,
   `osascript` from 27, where the menu says the banners are plain. `script`: a
   bare binary without a bundle, `osascript`. The menu lines are hidden while
   CacheBar's own Notifications setting is off. Until macOS has answered
   (`pending`, its prompt may be showing, or `unanswered`) posts are held, the
   newest per group, and delivered once it has, unless held over 5 minutes ("5m
   left" is no longer true then). `post` returns false when a notification was
   dropped because notifications are `off`, so a once-only notice (rule 15, the
   compatibility notice) is remembered as announced only once it was posted.
   Both centers get one identifier per session, so a session
   replaces its own earlier banner, never another's; `osascript` banners don't.
   Every `osascript` path (the app's and the CLI `--notify`) passes title and
   body as argv after `--`, never spliced into script text: without `--` a title
   starting with `-e` is an osascript option and can run shell commands. The CLI
   has no per-session replacement. No external notifier tool anywhere.
   `CacheBar --notifications` prints what macOS has on record.
   Superseded: until 2026-12-10 the route came from the request's result alone
   (`declined = !granted && error == nil`; any error meant "refused, use
   `NSUserNotificationCenter`"). That misread a switched-off app as refused and
   sent it to a fallback macOS 27 denies: nothing was posted and nothing said so
   (found on GcloudBar, which shares this design; latent here only because
   CacheBar happened to be allowed).
   Superseded: until 2026-12-11 a request with no grant, no error and no
   recorded denial was routed `off` ("the prompt was declined"), so posts were
   dropped where the README promised they were held until you answer; the
   settings were not read again while `pending`; and a poll already running when
   the Look-back changed could become the baseline, which announced chats the
   longer look-back brought in as having just gone cold.
9. **Settings precedence: argument > environment > Settings.** Arguments
   (`Arguments.swift`) are never saved. Settings live in the app's defaults
   (`com.michieltimmerman.cachebar`) and reach the script as `AI_CACHE_*`
   variables (`Knob` in `CacheBar.swift`: minutes → seconds etc.). Picking the
   script's default clears the setting, so the script's own default applies.
10. **JSON contract:** `--json` emits `{"sessions": [...], "budget": {...}}`;
    the Swift decoder falls back to a bare array for older scripts. Don't break
    either shape. Rows carry `ttl` and, for claude, `idle_compact` (the Swift
    side treats a missing one as false); the budget carries `calibration`
    (`source`, `windows`, `per_pct_5h`), which the golden contract checks pin.
11. **Deterministic output.** Everything time-relative reads `clock()`
    (`AI_CACHE_NOW` pins it); transcripts are sorted before use; `pct_int` rounds
    half up. `tests/golden/` is the behavioral reference for a future Swift port
    of the script, so keep it reproducible.
12. **mise is the task runner** (`mise run app|build|test|demo|dist|icon|status|json|compat|release|release-local|release-secrets`).
    Relaunch with plain `open`: `open -n` force-spawns duplicate instances and
    duplicate menu bar items.
13. The app must live in `~/Applications` (or `/Applications`) for `SMAppService`
    launch-at-login registration (a translocated copy says so in the menu), and it
    does **not** survive logout/reboot without that toggle. "The app disappeared"
    after a weekend is almost always this, not a crash.

14. **Format drift is checked, not assumed.** `ai-cache-bar.py --compat` holds
    the list of what the script reads (`CLAUDE_NEEDLES`, `CODEX_NEEDLES`, and the
    local-data checks). When the script starts reading a new field, add it there
    too, with what it serves and whether losing it is fatal. A needle is the
    bare text, never with quotes around it (facts table); the script tests
    refuse one that has a quote. The app runs it at
    launch and daily (after `--calibrate`, never overlapping it) and notifies once
    per `key` (the tool versions); `upstream-compat.yml` runs the needles weekly
    against the newest npm builds of Claude Code and Codex.
15. **The app checks for updates, never installs them.** Daily, the GitHub
    release API's `latest`, announced once per version (`updateNotified`).
    `lastUpdateCheck` is stamped only by a check that succeeded; one that failed
    (offline at login) is tried again after an hour (`updateRetryEvery`). The
    banner follows CacheBar's Notifications setting, like the compatibility
    notice; the menu item shows the release either way. `updateNotified` is set
    only once the banner was posted, so with notifications off the release is
    announced at the first check after they are on again.
    Sparkle stays out until releases are Developer ID signed and notarized.
    Superseded: until 2026-12-11 the stamp was written before the check, so a
    failed check waited a day; the banner ignored the Notifications setting; and
    a version counted as announced even when the banner was dropped.
16. **Polling is the clock, FSEvents is a shortcut.** `ChatWatcher` refreshes
    when a non-subagent `.jsonl` under `~/.claude/projects` or
    `~/.codex/sessions` changes, at most once per 2 s (`watchGap`, from the start
    of the last poll): a streaming chat writes many times a second. The last
    write of a burst still gets its poll. State still changes with time alone,
    so the 15 s poll stays. The script never writes under those folders (the e2e
    suite checks), or the watch would loop. Superseded: until 2026-12-11 every
    write asked for a poll.

## Commands

```sh
mise run app        # build + relaunch (the normal dev loop)
mise run test       # build, tests/script-tests.sh, tests/e2e.sh
mise run demo       # the app on fixture data with neutral titles (screenshots)
mise run status     # ai-cache-bar.py --text on your real data
./ai-cache-bar.py --json | python3 -m json.tool   # inspect the full contract
./ai-cache-bar.py --calibrate                     # force plan + codex remeasure; prints {"plan","plan_fit","codex"}
~/Applications/CacheBar.app/Contents/MacOS/CacheBar --status   # the Python the app would use, then --text
~/Applications/CacheBar.app/Contents/MacOS/CacheBar --notifications   # what macOS has on record for this copy (read-only)
```

## Testing without touching your real data

Never test by writing into the real `~/.claude` (synthetic transcripts, state
files, title cache). Everything is driven by a fixture HOME instead:

- **Inspect the script on fixture data.**
  ```sh
  tmp=$(mktemp -d); now=$(tests/make-fixtures.py "$tmp/home")
  env -i HOME="$tmp/home" PATH=/usr/bin:/bin AI_CACHE_NOW="$now" ./ai-cache-bar.py --text
  ```
  `--thin-history` gives the default-calibration path, `--no-quota` drops the
  synthetic rate-limit entry, `--now EPOCH` moves the fixture. `env -i` keeps
  your own `AI_CACHE_*` settings out, as `tests/script-tests.sh` does. The
  fixture's docstring lists what each chat exercises.
- **Notifications without waiting an hour.** Run `--notify` the same way. The
  first run only seeds the state file (in the fixture home); move the clock with
  `AI_CACHE_NOW` on the next run to see transitions post real banners, and a run
  with an unchanged clock must be silent.
- **New behavior** (a detector, a state): add the case to
  `tests/make-fixtures.py`, run `tests/script-tests.sh --update`, and review the
  golden diff line by line before committing it. The contract checks catch a
  broken calibration path even when the goldens are rewritten.
- **The app.** It takes its home from `$HOME`, so the same fixture works for it
  (its Settings still come from your real defaults).
  Test hooks: `CACHEBAR_DEBUG=1` (one line per event on stderr: `python:`,
  `vet:`, `script:`, `poll:`, `watch:`, `calibrate:`, `compat:`,
  `update check`, `notify:`, `notifications:`, `deliver:`, `menu note:`,
  `click:`, `opening`, `sleep:`, `wake:`, `unlock:`, `inbox:`,
  `settings window:`, `error:`; `menu note:` adds "(hidden: CacheBar's
  Notifications setting is off)" when that applies), `CACHEBAR_NO_BANNERS=1`
  (each delivery is logged as `deliver: <route>: <title>` instead of made, and
  macOS is never asked; `notifications: held …`, `notifications: not posted,
  they are off: …` and `notifications: dropped …` still show the route's
  decisions), `CACHEBAR_TIME_SCALE=N` (poll N× as often; the watch gap, the
  5-minute hold and the update intervals shrink with it), `CACHEBAR_SCRIPT`,
  `CACHEBAR_PYTHON`, `CACHEBAR_TEST_NOTIFICATION=1`,
  `CACHEBAR_TEST_NOTIFICATIONS=off|refused|native|pending|unanswered` (stands in
  for macOS's answer about notifications, which a test can't set; the app then
  never asks macOS),
  `CACHEBAR_TEST_INBOX=FILE`
  (actions read each tick: `refresh`, `test notification`, `sleep`, `wake`,
  `unlock`, `click`, `check updates`, `compat`, `settings`,
  `notification settings`, `notifications <answer>`: the stand-in answer
  changes while the app runs, as a flipped switch would),
  `CACHEBAR_UPDATE_URL` (a `file://` release JSON) and `CACHEBAR_OPEN_DRY_RUN=1`
  (log pages instead of opening them). `tests/e2e.sh` runs offline by default
  (the update feed is a missing file). It and `tests/demo.sh` are the worked
  examples.

## Hazards

- **NEVER open `claude://resume?session=<uuid>`, especially not against a live
  session.** It is not a navigate: it calls `importCliSession()` →
  `adoptCliSession()`, which **adopts the transcript into a brand-new
  `local_<uuid>` desktop session**: a clone. The deep-link call site passes no
  options, unlike the app's own resume picker (which passes `{title,
  transcript, beforeWrite: liveOwnershipRefusal}`), so the clone arrives
  untitled ("General Coding Session") and there is **no liveness guard**.
  Observed collateral from one firing: a worktree re-lease failure, the
  transcript migrated to a different project dir, and the original
  transcript's **thinking blocks stripped on disk** (irreversible). Evidence:
  `/Applications/Claude.app/Contents/Resources/app.asar` (both call sites) and
  `~/Library/Logs/Claude/main.log` lines `Resume deep link: importing CLI
  session …`, `Stripped thinking blocks from … (954 lines, 71
  empty-after-strip dropped)`, `[CCD] Migrated transcript … from … to …`.
- **`claude://code/continue?session=local_<uuid>`** validates
  (`session === "last" || /^local_[A-Za-z0-9-]{1,64}$/`) but its handler is
  behind an account feature gate that silently returns (log line
  `claudeURLHandler: code entry deep link gated off`). Right semantics, dead
  route.
- **Never parse Claude transcripts naively.** One API response is written as
  one line **per content block**, each repeating the same `message.usage`;
  totals come out ~2.5× too high unless you dedupe by `message.id`. Streaming
  partials/retries share a `requestId` (keep the last per id).
  `isSidechain: true` = subagent (own cache prefix, excluded from session rows,
  but ~34% of real token spend, so **included** in plan calibration).
- **Skip `model: "<synthetic>"` entries by model, not by `requestId`.** They
  carry all-zero usage. Compaction stubs have no `requestId`, but API-error
  notices such as rate-limit rejections do, so the `requestId` filter alone lets
  them through; until 2026-10-31 such a rejection was taken as the chat's last
  turn (0 cached, countdown restarted at the rejection).
- **Never assume the 1-hour TTL.** Read the tier from the newest turn that wrote
  cache (`cache_ttl()`); chats switch tiers mid-conversation and subagents use
  5 minutes. The warn lead (`warn_for()`, also what the Settings picker and
  `--warn-minutes` set) is meant for a 1-hour cache and scales with the TTL for
  shorter tiers; only a pinned `AI_CACHE_TTL_SECONDS` uses it as is.
- **A compaction writes no usage entry.** `/compact` appends a
  `{"isCompactSummary": true}` user entry (and a `<synthetic>` assistant stub
  with all-zero usage and no `requestId`). So between the compaction and the next
  real turn, the newest usage entry is the **pre-compaction** turn: reporting it
  gives the old prefix size and a countdown anchored before the compaction
  (observed: 13 min stale, 318k instead of 75k) and inflates the budget line.
  Hence the `compacted` state: track the newest `isCompactSummary` timestamp and
  compare it to the last usage entry's. The same marker also suppresses the
  cold-tax detector: the prefix rewrite on the first post-compaction turn is
  the compaction's doing, not idleness.
- **Transcripts are multi-MB.** The collector must stay on `tail_lines()`
  (bounded reads); full-file scans are allowed only once per session for
  titles, cached in `~/.claude/.ai-cache-bar-titles.json`, and in the
  calibrations, which `cached_fit()` limits to once a day (a claim stamp keeps
  concurrent polls from scanning too; an unwritable cache means defaults, not a
  rescan every poll).
- **Never sign a release with an Apple Development certificate.** Its signature
  carries the developer's personal Apple ID into every download, and it gains
  nothing over ad-hoc (no notarization, no native notifications).
- **Never compact a chat from outside it.** `claude -p --resume <id> "/compact"`
  (and the SDK equivalent) appends a `compact_boundary` to the transcript, but a
  live process that has the chat open keeps its in-memory history: its next turn
  ignores the compaction and the chain forks (the docs warn that two writers on
  one transcript lose messages). No deep link, hook (PreCompact/PostCompact only
  watch or block) or documented setting triggers a compaction after N idle
  minutes, and a cross-session message is an ordinary turn, which on a cold chat
  pays the full rewrite. The routes that are safe run in the owning process:
  Claude Code's idle compaction, `/compact` typed by the user, or sent over
  Remote Control. Established 2026-12-17 from the docs and the 2.1.347 bundle;
  `-p --resume` against a live desktop chat was deliberately not tried.
- Codex `session_meta` has its `type` at the **top level** of the line;
  `token_count` has it **nested** under `payload.type`. Handle both; they
  coexist in the same file.

## Platform facts and evidence

### Claude Code / desktop app

| Fact | Evidence / source |
|---|---|
| Prompt-cache TTL is chosen **per request**: mostly 1 h, sometimes 5 min; refreshed every turn | 2026-08-28: every local transcript then reported `ephemeral_1h_input_tokens`, never 5m, so a fixed 1 h was assumed (**superseded**). 2026-10-31: a scan of every local transcript's `cache_creation` split, deduped by `message.id`: 8 of the ~400 main transcripts wrote both tiers (switched mid-chat), none was 5m-only; every one of the 1,699 subagent transcripts that wrote cache used 5m. Both tiers in one turn was never seen. |
| Cache pricing | 5m-tier writes 1.25× base input, 1h-tier writes 2×, reads 0.1× (Anthropic's prompt-caching pricing). Earlier docs said 1.25× for the 1h tier (**wrong**). The calibration's 1.6 weight on 1h writes is exactly 2 / 1.25. |
| Rate-limit rejections are `<synthetic>` entries with a `requestId` | 2026-10-31: 147 synthetic entries with a `requestId` in local main transcripts, 61 of them carrying `quotaLimits`; 69 without (compaction stubs). |
| Chat titles live **in the transcript** | `{"type":"custom-title"}` / `{"type":"ai-title"}` entries; custom wins; matches the desktop app's list exactly. |
| Desktop session ids (`local_<uuid>`) ≠ transcript `sessionId` | Session store: `~/Library/Application Support/Claude/claude-code-sessions/<org>/…/local_*.json` (`cliSessionId` field). Only on-disk mapping from a transcript: `git-worktrees.json` → worktree path → `leasedBy`. Used here **only** to collapse a resumed chat's several transcripts into one row. |
| An adopted (cloned) session and the original **share one `.jsonl`** | Two store records with the same `cliSessionId` after the resume incident; archiving one is safe (demonstrated), deletion leaves a tombstone and keeps the file (inferred; prefer archive). |
| No safe deep link into an existing chat | See Hazards. |
| Plan usage is sampled locally, **only while the desktop app is open** | `~/Library/Application Support/Claude/plan-usage-history.json`: `{"version", "samples": [{"t": epoch_ms, "org", "u": {"fh": pct, "sd": pct}}]}`, five-hour / seven-day limits as whole percentages, ~30 days kept. Believed to be every ~5 min in August (**superseded**): on 2026-10-31 the file held 57 samples from 2026-09-30 to 2026-10-30, so gaps of hours to days. |
| The server's rate-limit verdict lands in transcripts | `quotaLimits {status, rateLimitType, resetsAt (epoch s), overageStatus, overageDisabledReason}`. `org_level_disabled` overage ⇒ 100% is a hard stop. |
| `statusLine` is CLI-only | The desktop app ignores it; upstream request anthropics/claude-code#41456. |
| Claude Code **compacts idle chats itself** (`idleCompaction`, default on), but only some | 2026-12-17. Docs (settings reference, changelog 2.1.299 terminal / 2.1.314 desktop): a conversation on the one-hour TTL, at or over `CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS` (default 200000, floor 100000), idle "about an hour" with the computer awake, is summarized (about minute 54) and the summary is used on the next message once the cache has expired; needs `autoCompactEnabled`, and in the desktop app `precomputeCompactionEnabled`. In transcripts: a `system`/`compact_boundary` entry with `compactMetadata.trigger: "auto"` and `precomputed: true`, written on return, plus an `isCompactSummary` entry (which the script already reads). Measured on the development Mac, 651 main transcripts since 2026-09-21: first seen 2026-10-28 (2.1.308); in the last three weeks 26 of 96 idle gaps over 200k were compacted on return, 0 of 109 under 200k, and 174 of all 205 gaps still paid a full rewrite; a compacted resume still wrote a median 52k (263k before the gap); no silent trimming without a marker. Why three in four covered chats were skipped is **not established** (sleep, a closed process and plan or flag gates are guesses). `<project>/<sessionId>/precompact.json` holds a precomputed summary, but the seven found were written at ~323k during a turn, and a 344k chat idle 65 min on an awake Mac got no new one: **not** a usable "summary ready" signal. `idle_compact_min()` reads the user's `~/.claude/settings.json` and `settings.local.json` only. |
| Claude Code's binary keeps its strings **without quotes** | 2026-12-17: in the 2.1.345 and 2.1.347 Mach-O binaries the desktop app installs, string literals sit in a table with nothing around them (`…Auto Mode Active<synthetic>Claude can't use…`, `…unlimitedai-titleagent-evicted…`). The needle `"<synthetic>"`, quotes included, was therefore reported lost by `upstream-compat.yml` on 2026-12-15 (2.1.347) and 2026-12-17 (2.1.351), after passing on 2026-12-07 (2.1.337), while 2.1.347 still writes `model: "<synthetic>"` entries (three in local transcripts on 2026-12-16). `"custom-title"` and `"ai-title"` still matched only because each also occurs once as a string that contains the quotes. Needles are bare text since. Which release after 2.1.337 changed the format is **not established**, and 2.1.351 was only seen through the workflow's log. Superseded: until 2026-12-17 those three needles carried their quotes (verified against 2.1.325 on 2026-11-27, whose JavaScript was still readable source). |
| `UNUserNotificationCenter` depends on **where the app lives, not its signature** | 2026-10-31, macOS 26: fresh-bundle-id probes requesting provisional authorization were granted, ad-hoc and Apple Development alike, from `~/Applications`, `~/Desktop`, `~/Downloads` and a repo's `.build` folder (launched with `open` or directly), and refused with `UNErrorDomain Code=1` ("Notifications are not allowed for this application") from `/private/tmp`. The installed Apple Development CacheBar logs `notifications: UNUserNotificationCenter`. Superseded beliefs: "an Apple Development certificate is enough" (August) and "only Developer ID builds" (the morning of 2026-10-31, from probes that happened to live under `/private/tmp`) were both **wrong**. Developer ID itself is untested. |
| `requestAuthorization` can't tell "switched off" from "refused" | 2026-12-10, macOS 27.2.1, on GcloudBar (same notification design): with "Allow notifications" off for the app in System Settings (`getNotificationSettings` → `authorizationStatus == .denied`), `requestAuthorization` came back with no grant **and** an error. So an error does not mean macOS refuses this copy; only the settings tell the two apart, and the app reads them after the request and on every tick. A request with no grant, no error and no recorded denial is routed `unanswered` (held, menu line, settings read again every tick). **Untested:** whether macOS ever answers that way was not observed; the route is defensive. Superseded (2026-10-31): "an error means macOS refuses the app this route; no error and no grant means the user said no". Superseded: until 2026-12-11 that last case was routed `off` and its posts dropped. |
| `NSUserNotificationCenter` works without authorization, but **not on macOS 27 next to `UNUserNotificationCenter`** | 2026-12-10, macOS 27.2.1, GcloudBar's unified log: usernoted denies the deprecated center to a process that has already talked to `UNUserNotificationCenter` ("Legacy client … connecting to modern client. You can't mix modern clients with legacy clients", then "Denying message 3"). Nothing is delivered and the app is told nothing. Asking for authorization is such talk, so the app uses this fallback only below macOS 27 (`Notifier.legacyUsable`) and `osascript` from 27. Whether the fallback still works on macOS 26 and older is **untested** since. Before (2026-10-31, superseded as a general fact): deprecated, but delivers from an ad-hoc or Apple Development signed bundle with no authorization request, shown as the posting app with its icon; a newer notification with the same `identifier` replaces the one still showing; "the app's fallback wherever macOS refuses the native route". |
| `/usr/bin/python3` is a stub without the Command Line Tools | Running it opens the CLT install dialog instead of running anything. `xcode-select -p` fails without CLT and never prompts, so `Pythons.vet` checks it first and never runs the stub. |
| Gatekeeper no longer lets right-click → Open bypass it (macOS 15+) | Un-notarized downloads need **System Settings → Privacy & Security → Open Anyway**, or `xattr -dr com.apple.quarantine`. Release notes say so whenever a build isn't notarized. |

### The plan-limit calibration

**The 2026-08-28 fit (history; the source of the fixed weights).** Fitted against
30 days of `plan-usage-history.json` samples joined to local transcripts
(`message.id`-deduped, subagents included):

```
U = Σ_model w × (input + cache_write_5m + 1.6 × cache_write_1h + 14 × output)
w: fable 2.0 · opus 1.0 · sonnet 0.4 · haiku 0.2
five-hour %  ≈ U / 179 000     seven-day % ≈ U / 1 500 000     (that account, August)
```

- Within a five-hour window, `fh` was linear in U (R² ≈ 1.000); six fully
  sampled windows agreed to ±4.5%; leave-one-out MAE 6.5%.
- **Cache reads weigh 0**: 94% of raw tokens, and the fit degrades monotonically
  as their weight rises (OLS coefficient slightly negative). This single fact
  drives the product: warm chats compacted for ~0.3pp, cold ones for ~2pp.
- fable/opus = 2.0 was recovered **by the fit**, matching the list-price input
  ratio; sonnet/haiku weights rest on <1% of the data.
- Output multiplier and divisor are only jointly identified (14×/179k ≡
  18×/206k); treat the pair as one calibration.
- The seven-day divisor rested on 3 windows disagreeing by 44%: order of
  magnitude only; never alert on it.

**Self-calibration (since 0.1.0).** The weights stay fixed; the divisor differs
per plan tier, so it is refitted on each Mac:

- `_usage_events`: (time, U) per API response from every transcript, subagents
  included, deduped by `message.id`, `<synthetic>` skipped.
- `_plan_windows`: windows chained from local usage. One opens at the first
  response after the previous one closed and ends five hours later, or earlier at
  a sample reading 0 or lower than an earlier one (proof the server's window had
  already reset, e.g. opened from another device). U counts usage up to the
  window's peak sample.
- `_measure_plan`: windows peaking in [5, 100) with U > 0; least squares through
  the origin; needs ≥ 3 windows (`PLAN_MIN_WINDOWS`) and a divisor within
  2,000–5,000,000 (`PLAN_FIT_RANGE`); last 31 days; newest sample's `org` only.
  Keeps aggregates only.
- `plan_calibration`: `source` "env" (`AI_CACHE_5H_PER_PCT`, no fit), "fitted",
  or "default" (179,000). The seven-day divisor is 1,500,000 scaled by the same
  ratio: an assumption that a plan tier scales both limits alike, not a
  measurement.
- `cached_fit`: `~/.claude/.ai-cache-bar-plan.json`, redone daily or on
  `--calibrate`. The app runs `--calibrate` at launch and daily in the background
  (600 s timeout) and sets `AI_CACHE_INLINE_FIT=0` for its polls, which are killed
  after 20 s: a month of transcripts took 6.6–30 s to scan on the author's Mac.
  `--calibrate` prints `{"plan", "plan_fit", "codex"}`.
- `budget`: five-hour figures are null once the newest sample is ≥ 5 h old
  (seven-day: ≥ 7 days), because that window has since reset.
- Check of the method: the fixture's simulated server charges 1% per 120,000
  and the fit recovers 119,302 (7 windows, R² 0.999).

**2026-10-31 findings on real data** (development Mac, `--calibrate`):

- The desktop app samples only while open (57 samples in 30 days, see the facts
  table), so most windows have no sample and can't be used.
- Usage from other devices raises `fh` without local tokens. A reset it causes is
  detected; extra usage inside a window is not, and biases that window.
- This account's fit: **279,989 per 1% from 6 windows, R² 0.956**, against
  179,000 in August (×1.56). Whether the plan, the limits, or the weights'
  validity changed is unknown. 179,000 is only the fallback now; don't present
  it as current.

### Codex

| Fact | Evidence / source |
|---|---|
| A resume spawns a **new rollout file**; all carry the same `session_id` | `~/.codex/sessions/<y>/<m>/<d>/rollout-<ts>-<session_id>[_<sub>].jsonl`, `session_meta` head line. One real session showed as 5 files in 4h; dedupe by id. |
| Chat names live in `~/.codex/session_index.jsonl` | `{"id", "thread_name", "updated_at"}`, last entry wins; covers auto-generated names and user renames. Rollouts never carry a title. |
| Per-call usage | `token_count` events → `payload.info.last_token_usage.{input_tokens, cached_input_tokens, …}`. |
| Eviction curve (that account, 1,019 pairs, 2026-08-28) | ~100% hits ≤10 min idle, ~70% between 10 and ~43 min, none ≥2 h. Matches OpenAI's prompt-caching guidance ("typically cleared after 5–10 minutes of inactivity, always within one hour"). No contractual TTL exists, hence estimate-only display. |
| Self-calibration | `_measure_codex()`: (idle gap → hit?) pairs, prompts ≥5k tokens only; `warm_s` = last gap bucket with hit-share ≥80% (floor 300s), `dead_s` = longest observed survival +60s (at least 2 × `warm_s`, cap 2h), `maybe_pct` = hit-share in between. Cached through `cached_fit()` in `~/.claude/.ai-cache-bar-codex.json`, remeasured on app launch (`--calibrate`) and at most daily otherwise; <100 usable pairs (or no hit or no miss) → defaults 600s/3600s/50%. No `~/.codex/sessions` → no rows and no scan. |

### The cold-tax (rewrite) detector

Signature in a transcript's last two turns: previous turn's cached total >5k, gap
≥ the session's TTL, newest turn's `cache_creation` ≥ `AI_CACHE_REWRITE_MIN` with
`cache_read` < 50% of the previous total, and no compaction in between. Priced as
`w_model × wrote × write_weight(ttl) / per_pct_5h` pp of the five-hour limit
(`write_weight`: 1.6 for the 1h tier, 1.0 for 5m; `per_pct_5h` from the active
calibration). Notify once per event, only while fresh (≤30 min).

## Distribution and signing

- **Local builds** (`packaging/build.sh`): the first Developer ID Application or
  Apple Development identity in the keychain, else ad-hoc (`CODESIGN_IDENTITY`
  overrides; `-` forces ad-hoc). `SHARED=1` (set by `mise run dist`,
  `release.sh --local` and `release.yml`) only accepts a Developer ID or ad-hoc and
  fails on anything else. A Developer ID gets the hardened runtime and a
  timestamp. Version from `VERSION`, else the latest git tag, else `0.0.0-dev`;
  build number = commit count.
- **Releases** are universal and versioned from the tag. `release.yml` signs
  with a Developer ID and notarizes (`notarytool` + `stapler`) when the repo
  secrets exist (`mise run release-secrets`), otherwise ad-hoc, with release notes
  explaining "Open Anyway". `release.sh --local` uses a keychain Developer ID or
  ad-hoc, never Apple Development, and does not notarize. `release.yml` stands
  down when the release already exists (the `--local` path created it).
- Native notifications don't depend on the signature (see the facts table);
  where macOS refuses them the app uses the `NSUserNotificationCenter` fallback
  below macOS 27 and `osascript` from 27 (superseded 2026-12-10: "the
  `NSUserNotificationCenter` fallback" on every macOS). Switched off in System
  Settings is not refused: nothing is posted, and the menu says so.
  Notification authorization is cached per bundle id (`CACHEBAR_BUNDLE_ID` for a
  fresh one).
- `release.sh` refuses a dirty tree, a branch other than `main`, an existing tag,
  or a `main` that differs from the GitHub remote's, and runs the build, script
  tests and e2e tests before tagging. The scripts pick the remote whose URL
  contains github.com, whatever its name (`REMOTE=` overrides).
