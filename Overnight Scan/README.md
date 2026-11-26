# Overnight scan: top findings (2026-11-26)

8 agents scanned Yap's sources for performance problems, waste and bugs. They read the code only, and each finding was checked against its callers. The full reports, about 113 findings plus 16 bugs, are in `1-engines.md` … `8-everything-else.md`. The `#n` after each item is that finding's number in its report.

Spot-checked by hand: helper poll (1), scheduled send (2), the 2,048 cap (bug A). All three hold.

## Fix first: big win, small effort

| # | What | Where | Effort | Report |
|---|------|-------|--------|--------|
| 1 | **The helper polls windows at 10 Hz forever.** On stock CEF no tab is ever "externally hosted", so `PollBusyReason` never returns nil. Each tick walks every tab's view and layer tree on Chromium's UI thread. Biggest idle CPU and battery cost. | `YabCore/src/core.mm:1559` | S | 1 #1 |
| 2 | **A scheduled send makes every mail sync count as news** (bug). `pendingOps > 0` sets `news = true`, so the whole after-mail pipeline reruns every 10–30 s while a Send Later waits. | `Sources/Fast/MailCenter.swift:434` | S | 5 #1 |
| 3 | **30 Hz pointer polling per window** while the sidebar is hidden, on the right, or in full screen. Closed windows never release theirs (Brim leak). | `Sources/Fast/Lights.swift:1089`, `:860` | S–M | 8 #4, #5 |
| 4 | **The diary's page-reading script costs O(divs × paragraphs) on every visit.** It's on by default and blocks the page for tens to hundreds of ms after load on long pages. | `Sources/Fast/DiaryPage.swift:150` | S | 8 #1 |
| 5 | **The sign-in script rescans the form and posts to Yab on every keystroke** in any `<input>`, on every site, in both engines. | `Resources/PageScripts/forms.js:947` | S | 4 #1 |
| 6 | **Focus into an empty form box reads all saved addresses from the Keychain twice, on the main thread.** | `Sources/Fast/WalletKeep.swift:162` | S | 4 #2 |
| 7 | **The floating video asks for subtitles 5×/s** even with subtitles off. | `Sources/Fast/Float.swift:749` | S | 3 #2 |
| 8 | **Every page message from Chromium gets a reply round trip,** including scroll at 10 Hz. | `Sources/Fast/ChromiumPage+Scripts.swift:337` | S | 1 #4 |
| 9 | **Yap is built without whole-module optimization.** Worth one A/B run, since it could speed up everything Swift-heavy. | `build.sh:226` | S | 8 #6 |

## Bigger wins, more work

| # | What | Where | Effort | Report |
|---|------|-------|--------|--------|
| 10 | **Every WebKit navigation waits on the extension catalog.** That's two serial helper round trips plus a rebuild, even when nothing changed. | `Sources/Fast/ChromiumDRMExtensions.swift:339` | M | 1 #2 |
| 11 | **History rewrites its whole file and rebuilds its index on every visit and title change** (≤2 s per tab with a ticking title). The diary FTS does a full scan too. | `Sources/Fast/History.swift:186`, `Diary.swift:296` | M–L | 8 #2, #3 |
| 12 | **Mail redoes too much after every sync with any change.** It re-parses weeks of mail bodies, then reloads the list, column and labels on the main thread, even when mail is closed. | `Sources/MailCore/MailSense.swift:669`, `Sources/Fast/MailDesk.swift:734` | M | 5 #2, #3 |
| 13 | **The main thread waits on the mail SQLite writer** in ⌘K typing, code boxes and window focus. | `Sources/Fast/MailCenter.swift:372` | S–M | 5 #4 |
| 14 | **Sync polls every 30 s while idle and never purges deleted records,** so each reconcile gets slower every week. | `Sources/Fast/SyncCenter.swift:1015`, `Sources/SyncKit/Journal.swift:170` | M | 7 #1, #2 |
| 15 | **A new agent chat waits on two extra CLI runs,** a quota check then `auth status`, before its CLI starts. | `Sources/Fast/Agents.swift:1309` | M | 6 #1 |
| 16 | **Every agent step rewrites and saves the chat, reorders the list and invalidates every agent view.** | `Sources/Fast/Agents.swift:795` | M–L | 6 #2, #3 |
| 17 | **The extension storage sweep opens hidden Chromium tabs every 20 s.** | `Sources/Fast/ChromiumExtensionSync.swift:64` | M | 1 #3 |
| 18 | **One WebKit page (Twitch) wakes WebKit copies of all ~14 extensions** for the rest of the session. | `Sources/Fast/ExtensionSignIns.swift:162` | M | 2 #4 |
| 19 | **Per-keystroke waste in the address bar.** Menu targets are rebuilt and all bookmarks and tabs walked each key, the query is normalized ~200×, and userscript regexes are recompiled. | `Browser.swift:7484`, `Query.swift:1047`, `Userscript.swift:195` | S–M | 3 #1, #3 · 8 #9 · 4 #3 |

## Bugs worth fixing

- **Agent native changes stop for good after 2,048 operations.** Nothing ever prunes the journal. `Sources/Fast/NativeChanges.swift:117` (7 A)
- **The mail memory is built even with agents off.** It checks `allowed` where `wanted` is meant. `Sources/Fast/MailRecall.swift:304` (5 B2)
- **The Dia tab import hangs 20 s and imports nothing for large sessions.** `Sources/Fast/TabImport.swift:737` (2)
- **A new window can get no Brim,** so edge reveal and peek are dead, because the cache is keyed by object address. `Sources/Fast/Lights.swift:863` (8 B1). Same pattern in `ActionIcons.inky`, `Places.swift:2160` (3 B1).
- **A PAC proxy cache reset drops the host it just worked out.** `Sources/Fast/ExtensionProxy.swift:241` (4)
- **The cookie scope keeps the alphabetically first 32 paths, not the shortest.** `Sources/Fast/ChromiumSwitchCookies.swift:83` (1 B1)
- **WebKit userscripts leak a `WKUserScript` per `GM_setValue`.** `Sources/Fast/Userscripts.swift:77` (4 #4)

## Fix status (2026-11-26, build 202611261202, installed)

All 8 areas were worked through. About 100 of the 113 findings and 15 of the 16 bugs are fixed in full or in part. Each area's agent report is in its thread; the main gaps:

- **Not done, need a decision:**
  - Chromium screen share is still 30 fps at JPEG 0.9 (lowering changes what people see).
  - A hidden extension page could stay alive per profile instead of reopening every 20 s (memory for CPU).
  - Yap's own finished chats could be freed from memory.
- **Skipped as risky:**
  - Mail list paging (#5-9, needs a design pass).
  - Chromium certificate on demand (#1-13, the "not trusted" warning would show late).
  - Early script arming (#1-5).
  - Chromium tabs skipping their WebKit configuration (#2-5, touches every place a tab is made).
  - The 80/50 ms fill delays (#3-7).
  - Selection commands' 100 ms poll (#3-6).
  - Splitting the agents' one publisher (#6-3, only the cheap part is done).
- **Behavior trade-offs:**
  - IMAP folders other than the inbox show new mail within about 3 min (the inbox is instant over IDLE).
  - A floating video's first subtitle line can be up to 0.8 s later.
  - `GM_setValue` is written 0.5 s after the last call.
  - Session cookies are saved every 30 s, backing off to 2 min.

**Checked live in a hidden copy:**
- Idle CPU is down by about a third, and the helper's main process is about halved.
- Page loads are unchanged within network noise.
- Twitch's first open took 3.8–5.4 s, against 12.8 s on the old build.
- A visit made right before quit is now kept (the old build lost it).
- `launches.jsonl` rotated from 9.8 MB.

**Not checkable headless, try by hand:**
- Edge reveal with the sidebar hidden: left, right and full screen.
- Mail and Sync, which are off in test worlds.
- Autofill and sign-in lists.
- Snippets.
- Userscripts.
- Extension side panels.

**Tests:** no failure is caused by the fixes. 51 fail at upstream 31df560 too, the rest are timing flakes, and 6 are tests not updated for earlier Yap design changes.
