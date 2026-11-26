# Overnight scan 5: Mail

## Summary
- A scheduled Send Later (or any op stuck retrying) makes every quiet sync count as new mail. That reruns the whole after-mail pipeline every 10–30 s for as long as the op waits. This is a bug and the biggest idle-CPU win.
- After any sync that changes anything (even reading a mail on your phone), Yab re-parses a week to two weeks of mail bodies from scratch. Every store change then reloads the mail list, column and labels on the main thread, even when mail isn't open.
- The main thread reads the sync's own SQLite queue on hot paths (every beat, ⌘K typing, code boxes, window focus), so it can stall behind sync writes. The mail memory is also built for everyone, not just people who turned agents on.

## Findings

### 1. A scheduled send makes every sync look like new mail (bug)
`Sources/Fast/MailCenter.swift:434`
- **What's wrong:** `if store.pendingOps > 0 { news = true }`. `pendingOps` counts every row in `ops`, including Send Later rows whose `not_before` is hours away, and ops waiting to retry. While any of those exist, every sync goes down the `news` path (`MailCenter.swift:487`): `wake`, `note()` (full UI reload), `skip`, and `sense` (finding 2).
- **When it runs / what you feel:** Every beat for as long as the op waits: 10 s with mail in front, 15 s with Yab active, 30 s or 5 min behind other apps. You get steady CPU and battery drain, and the list redraws for nothing.
- **Fix:** Only set `news` when `flush` actually finished or dropped an op. For example, have `flush` return how many it did, or compare `pending` before and after.
- **Effort:** S. **Confidence:** high.

### 2. Every sync with a change re-parses weeks of mail from scratch
`Sources/MailCore/MailSense.swift:669`, `Sources/MailCore/MailPromise.swift:347`, `Sources/Fast/MailCenter.swift:600`
- **What's wrong:** `sense()` runs after every sync with `news`, and a label change from another device counts as news. Each run does all of this:
  - MailSense reloads every inbox thread of the last week (up to 300). For each one it runs `store.messages(thread:)` with full text and HTML, then all the rules regexes, and re-reads and rewrites codes.
  - MailPromise reloads up to 400 Sent and Inbox threads from 14 days, with bodies, and runs the promise regexes again.
  - It also runs MailKindLabels, two or three `MailNotify.look` passes, `Routines.mailCame` and `Hints.compose`.
  - Nothing is incremental. The already-known `sense` row is only used after the full reparse.
- **When it runs / what you feel:** Every 10–30 s whenever anything changed (read on your phone, archived elsewhere). You get background CPU spikes and fan or battery drain.
- **Fix:** Skip threads whose last message id matches the kept `sense` row, or their stored promise row, before loading messages. Only parse threads whose newest message changed since the last run.
- **Effort:** M. **Confidence:** high.

### 3. Mail UI reloads on every store change, even with mail closed
`Sources/Fast/MailDesk.swift:734`, `Sources/Fast/MailSpace.swift:533`/`538`, `Sources/Fast/MailLabels.swift:129`, `Sources/Fast/AppStartup.swift:85`
- **What's wrong:** MailDesk is created at launch (the "desks" stage). It, MailList and MailLabels all reload on every `changed` tick, whether or not mail is open, and all on the main thread. Each reload does:
  - MailDesk: `load()` re-reads the whole list.
  - MailList: `reload()` re-reads counts and needs-you for each account, makes the kept rows, and runs `dated()`.
  - MailLabels: `reload()` reads labels.
  - On top of that, `recount()` computes needs-you again.
- **Why it multiplies:** MailSense calls `changed()` once after the rules pass whenever any thread exists (`MailSense.swift:705`, true even if nothing changed), then once per model reading (up to 40). One sync can trigger dozens of full reloads.
- **When it runs / what you feel:** After every sync with news, all day, while you browse. You get main-thread hitches during page loads and typing.
- **Fix:**
  - Skip `MailDesk.load` and `MailList.dated` while no mail page is visible, and mark them dirty for the next show.
  - Only fire `changed()` from MailSense when it actually kept something.
- **Effort:** M. **Confidence:** high.

### 4. Main thread waits on the sync's writer queue on hot paths
`Sources/Fast/MailCenter.swift:372`, `:333`, `:774`; `Sources/Fast/MailField.swift:473`; `Sources/Fast/MailCodes.swift:389`; `Sources/Fast/MailLinks.swift:96`
- **What's wrong:** MailStore runs every call through `queue.sync` on one serial utility queue, which the sync also uses for writes. Only some UI paths use the read-only `store.off`. These call the writer from the main thread:
  - `schedule()`: snoozes and followups for each account, on every call, including app activate and resign.
  - `wake()` on every beat.
  - `recount()`: `stampedFacts`, plus a full scan when the badge is set to Unread.
  - ⌘K mail search on every keystroke (`engine.store.search`).
  - The code box, every 3 s while a quick sync runs every 2 s (`center.recent`, which loads full bodies plus one `code(message:)` query per mail).
  - `MailLinks.look` on every window focus change.
- **When it runs / what you feel:** The main thread stalls for the length of any write transaction in flight: a prune of 400 bodies, a bulk relabel, `tallyAll`, or a MailSense write of 300 rows. You feel typing lag in ⌘K and in code boxes, and hitches when switching windows.
- **Fix:** Route these reads through `store.off`, the WAL reader that already exists for exactly this. `schedule()`'s snooze and followup times could also be cached in memory and updated when they change.
- **Effort:** S–M. **Confidence:** high (that it runs and blocks), medium (how long it blocks).

### 5. Mail memory is built even with agents off (bug)
`Sources/Fast/MailRecall.swift:304`
- **What's wrong:** `attach` checks `Self.allowed`, which defaults to true. The build and recall check `Self.wanted`, which also requires `mail.agents`, and that is off until the person turns it on. So for everyone with mail:
  - Each account opens a second SQLite file.
  - Every body the sync fetches is cut into 800-character pieces and written to it, with an FTS index, todo rows and Cyrillic lemmatizing (`MailMemory.later` → `put`).
  - A background scheduler wakes every 15 min.
  - None of it can be used until agents are on.
- **When it runs / what you feel:** On every fetch that brings bodies, forever. You get disk growth and background CPU for nothing.
- **Fix:** Gate `attach` (and `turn()`) on `wanted`, and attach when agents get turned on.
- **Effort:** S. **Confidence:** high.

### 6. IMAP accounts poll every folder every beat despite IDLE
`Sources/MailCore/MailIMAPAccount.swift:465`, `:712`, `:586`, `:484`
- **What's wrong:** IDLE on INBOX already pushes new mail (`pushed`). The cadence still runs a full `sync()` every 10–15 s. Each one SELECTs every kept folder, which on Gmail-over-IMAP means every user label. It also fetches flags (the newest 500 when the server has no CONDSTORE), writes each folder's state row, and writes three meta rows (`synced`, `tallied`, `peopled`).
- **When it runs / what you feel:** All day for IMAP accounts, and new Gmail accounts now connect over IMAP (`MailCenter.swift` `newGmailConnectionNotice`). You get network traffic, wakeups and idle disk writes.
- **Fix:** While IDLE is live, sync the inbox only when pushed, and sweep other folders on a slow timer (2–5 min). Skip `places.set` and `store.set("synced")` when nothing changed.
- **Effort:** M. **Confidence:** high.

### 7. Per-beat bookkeeping repeats the same queries
`Sources/Fast/MailCenter.swift:333–342`, `Sources/MailCore/MailFollowup.swift:155`
- **What's wrong:** Every tick, `wake()` runs for each account and does all of this:
  - `MailOps.wakeDue`: snoozes, plus `lastFromOthers` for each snooze.
  - `MailFollowups.check`: followups, snoozes, and `messages(thread:)` with bodies for every reminded thread.
  - `MailLater.waiting` for this store, then for all stores again. That makes it O(accounts²), with three queries each.
  - A `fileExists` stat.
  - Then `schedule()` reads snoozes and followups again.
- **When it runs / what you feel:** Every 10–30 s on the main thread. It adds up with finding 4.
- **Fix:** Compute `waiting` once per tick over all stores. Only run `MailFollowups.check` after a sync brought mail or a reminder is due. Reuse the snooze and followup lists read in `wake` for `schedule`.
- **Effort:** S. **Confidence:** high.

### 8. "Today" line builds 300 thread summaries to find 3
`Sources/Fast/MailSpace.swift:597` (called from `:563`)
- **What's wrong:** `dated()` calls `MailSplit.threads(.needs, limit: 300)`, which builds full summaries (every message head of 300 threads, plus done-waiting, muted and backfilled lookups). It then keeps only threads with a due date. `MailSplit.Facts` already has `due`.
- **When it runs / what you feel:** On every store change (finding 3), on the main thread, through the writer queue.
- **Fix:** Filter the facts by `due` first, then fetch summaries only for those few ids.
- **Effort:** S. **Confidence:** high.

### 9. Scrolling a long list re-reads every row each page
`Sources/Fast/MailDesk.swift:889`
- **What's wrong:** `more()` adds 100 to `depth` and calls `load()`, which re-reads and rebuilds rows 0 to `depth`. Scrolling to 1,000 rows reads 100+200+…+1,000 summaries. From then on, every change-driven `load()` re-reads all 1,000 on the main thread.
- **When it runs / what you feel:** Scrolling Other, Archive, Sent or label lists. You get stutter at each page boundary and heavier reloads afterwards.
- **Fix:** Append only the next page's ids, and on change reload only the visible window (or diff by facts).
- **Effort:** M. **Confidence:** high.

### 10. Notification look does N+1 queries and builds rows before filtering
`Sources/Fast/MailNotify.swift:325`
- **What's wrong:**
  - Inbox mode builds 300 inbox summaries, then calls `store.sensed($0.id)` one at a time for each. A batched `sensed(ids)` exists.
  - Needs mode builds 100 summaries through `MailSplit.threads` before applying `thread.last > since` (at most an hour).
  - This runs two or three times per sync with news.
- **When it runs / what you feel:** Background, after each sync with news. Mostly CPU and queue contention.
- **Fix:** Filter facts by `last > since` first, then fetch summaries and `sensed` in one batch for the few left.
- **Effort:** S. **Confidence:** high.

### 11. Dock "Unread" badge scans every message on each recount
`Sources/MailCore/MailStore.swift:1314`, called from `Sources/Fast/MailCenter.swift:774`
- **What's wrong:** `unreadThreads()` runs `COUNT(DISTINCT thread) FROM messages WHERE labels LIKE … AND labels LIKE …`, a full table scan with no usable index. It runs on the main thread through the writer queue, after every change.
- **When it runs / what you feel:** Only when Settings › Mail › Count is set to Unread. Then every change costs a scan of tens of thousands of rows.
- **Fix:** Count from `threads` (`inbox = 1 AND unread = 1`), or keep it in the same pass as `stampedFacts`.
- **Effort:** S. **Confidence:** high.

### 12. First sync writes one transaction per message
`Sources/MailCore/MailSync.swift:553`
- **What's wrong:** `fetch` calls `store.put` for each single message. Each call opens its own BEGIN/COMMIT, re-tallies the thread, bumps the `mail-version` meta row (which throws away `threadMap`), and hands one message to the memory.
- **When it runs / what you feel:** A first sync or a big catch-up (thousands of messages). The writer queue is busy far longer than it needs to be, which feeds finding 4.
- **Fix:** Buffer finished fetches and `put` them in batches of about 25–50.
- **Effort:** S. **Confidence:** medium.

### 13. Regexes compiled on every call
`Sources/MailCore/HTMLText.swift:31`, `Sources/MailCore/MailCodeWords.swift:131`, `Sources/MailCore/MailEvent.swift:348`
- **What's wrong:** `HTMLText.entities` builds an `NSRegularExpression` on every call, and it runs for every HTML body turned to plain text. `MailCodeWords.capture` compiles a new one for each pattern, six call sites per code mail. `MailEvent.title` compiles its prefix regex on every call.
- **When it runs / what you feel:** Codes, purchases, compose and sense passes. Small but constant CPU.
- **Fix:** Make them `static let`.
- **Effort:** S. **Confidence:** high.

### 14. Launch-time disk work on the main thread for each account
`Sources/Fast/MailCenter.swift:246`, `:261`
- **What's wrong:** `make` and `makeIMAP` run on the main thread and call:
  - `MailAttach.sweep`: a directory listing, `MailStore.beside` moving the folder, and a `draftsWithFiles` query.
  - `MailNotify.begin`: a meta read.
  - For each account, right after the store opened off the main thread.
- **When it runs / what you feel:** Once per launch per account. A few milliseconds each, close to the first frame.
- **Fix:** Do the sweep inside the detached `open` task, before hopping to the main actor.
- **Effort:** S. **Confidence:** medium.

## Bugs spotted

### B1. Scheduled sends make every sync count as news
`Sources/Fast/MailCenter.swift:434`. See finding 1.
- **Effort:** S. **Confidence:** high.

### B2. Mail memory built without agent consent
`Sources/Fast/MailRecall.swift:304`. `allowed` is checked where `wanted` is meant. See finding 5.
- **Effort:** S. **Confidence:** high.

### B3. `mail.recount` budget span measures nothing
`Sources/Fast/MailCenter.swift:775`
- **What's wrong:** The `MainBudget` span opens and closes around scheduling only. The real work runs 0.3 s later inside `asyncAfter`, so hang and budget reports never see recount's cost.
- **Fix:** Move the span into the `asyncAfter` block.
- **Effort:** S. **Confidence:** high.

### B4. MailSense says "changed" when nothing changed
`Sources/MailCore/MailSense.swift:705`
- **What's wrong:** `if !pending.isEmpty || !threads.isEmpty { changed() }` is true on nearly every run, even when `kept` is empty. It triggers a full UI reload and recount (finding 3).
- **Fix:** Use `!kept.isEmpty || !pending.isEmpty`.
- **Effort:** S. **Confidence:** high.

## Dead code and duplication
- `Sources/Fast/MailCenter.swift:653–701`: `act()` repeats `acted()`'s `asyncAfter` block (flush, then `countLabels`, then `MailLabels.reload`). It also has a leftover `_ = self` at line 666.
- `Sources/MailCore/MailIMAPAccount.swift:250–251`: `let delimiter = …; _ = delimiter` is unused.
- Needs-you is computed twice per change: `MailList.reload` (`Sources/Fast/MailSpace.swift:548`, `MailDesk.needYou`) and `MailCenter.recount` (`MailDesk.needing`). One result could feed both.
- `Sources/Fast/MailCenter.swift:240–262`: `make` and `makeIMAP` repeat the same `MailNotify.begin`, `MailAttach.sweep` and `MailFiles.attach` setup.
