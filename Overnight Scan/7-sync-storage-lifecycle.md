# 7. Sync, storage, persistence and app lifecycle

Scanned: Sources/Fast `Sync*`, `Hoard*`, `Kept*`, `Download*`, `Capture*`, `Share*`, `Store*`, `App*`, `Launch*`, `Native*`, plus Sources/SyncKit, YabStore, YabUpdate, YabUpdater, and the launch/quit path in `Links.swift` / `AppStartup.swift`.

## Summary

1. With Sync on, Yab polls every 30 s while idle: it re-reads history, the memory folder, small files and every custom icon, and the journal JSON-decodes every record, including deleted ones that are never purged. Idle CPU goes up every week the Mac stays signed in. Make the flush event-driven and purge tombstones.
2. Screen sharing into a Chromium tab sends 30 fps, quality-0.9 JPEGs that are base64-encoded and handed to the page from the main thread. On stock CEF, every Chromium share goes this way.
3. The agent "native changes" journal is never pruned and hard-stops at 2,048 entries (a bug). It is also rewritten whole on the main thread on each change and loaded on the main thread when the first window opens.

Launch itself is in good shape. Non-window work already goes through `Startup.later`, and I found nothing heavy left in front of the first window.

## Findings

### 1. Sync rereads everything every 30 s while idle
`Sources/Fast/SyncCenter.swift:1015`, read at `:1146-1175`, told at `:1179-1217`
- **What's wrong:** A 30 s timer marks file, answer, icon, memory, visit and chat as due, whether or not anything changed. On the main thread, each flush filters all history for the last 14 days (`:1163`) and runs `flushChats`. On the sync queue, it walks and reads every `.md` in the memory folder (`SyncShapes.swift:180`), reads and decodes 8 JSON files (`:309`), and base64-encodes every custom icon (`:333`). Each collection then goes through `Journal.reconcile`, which reads and JSON-decodes every record of the collection.
- **When / what you feel:** Every 30 s, all day, while Sync is on, even with the Mac idle. You feel it as battery drain and CPU wake-ups, plus a main-thread slice every 30 s.
- **Fix:** Mark collections due only when they change: History, Chats and Memory already know when they write, and the small files could use a `DispatchSource` folder watch or an mtime check. Keep a slow fallback (5-10 min) if needed.
- **Effort:** M. **Confidence:** high.

### 2. Sync journal never purges deleted records, so every reconcile keeps getting slower
`Sources/SyncKit/Journal.swift:170` (`SELECT body, version FROM records WHERE collection = ?`); nothing in SyncKit or Sync* runs `DELETE FROM records`
- **What's wrong:** A removed record stays in the table as a tombstone forever. Every place that leaves the 14-day history window becomes one, and so does every removed chat step and send. `reconcile`, `all()` and `living()` read and JSON-decode tombstones too, and only filter them out afterwards.
- **When / what you feel:** Every flush (finding 1) and every delivery. The work grows with every page ever synced, so sync's idle CPU climbs over the months. The code's own note puts it at 130 ms per 5,100 records (`SyncCenter.swift:1445`).
- **Fix:** Purge tombstones that the server has acknowledged (`dirty = 0`) once they are older than N days. Or add an `alive` column and filter in SQL so that dead rows are never decoded.
- **Effort:** M. **Confidence:** high.

### 3. Any defaults write anywhere triggers a full settings sync
`Sources/Fast/SyncCenter.swift:948`; `SyncShapes.swift:643-651`
- **What's wrong:** The code observes `UserDefaults.didChangeNotification` with `object: nil`, so it fires for any `UserDefaults` instance in the process, including AppKit's own writes. Each one schedules a flush 0.3 s later. That flush builds `Store.settings.dictionaryRepresentation()` (every key, including the global domain) on the main thread, then reconciles the whole setting collection and reads it a second time with `journal.living(setting)` just to pull out shortcuts.
- **When / what you feel:** Every time any setting or other defaults key is written, while Sync is on: a main-thread copy of all defaults plus a background decode of every setting record.
- **Fix:** Pass `object: Store.settings`. Before flushing, compare a cheap hash of only the keys that sync, and skip the flush when the hash is unchanged.
- **Effort:** S. **Confidence:** medium (the mechanism is certain; how often it fires depends on the defaults traffic).

### 4. Screen share into Chromium: per-frame JPEG and base64 on the main thread
`Sources/Fast/ShareFeed.swift:216-233`; `Sources/Fast/Share.swift:1186`, `:1208`
- **What's wrong:** For any Chromium consumer, the feed encodes every captured frame as a JPEG at quality 0.9, up to 1080p and 30 fps. Each chunk is then base64-encoded and sent through `web.call` on the main thread. A 1080p JPEG at 0.9 is several hundred KB, so that is roughly 10-20 MB/s of base64 string building on main, plus IPC to YabCore.
- **When / what you feel:** Whenever you share a screen, window or tab into a Chromium-tab call (Meet and others). On stock CEF that is every Chromium share. You may feel UI hitching and high CPU and fan during the call.
- **Fix:** Base64-encode on the feed queue, not the main thread. For JPEG, cap at about 15 fps and quality 0.6-0.7. Only use JPEG when the codec probe says H.264 is unsupported, rather than for every Chromium consumer.
- **Effort:** S. **Confidence:** medium (read from the code, not measured).

### 5. Wallet change check polls every 2 s forever
`Sources/Fast/SyncCenter.swift:962`
- **What's wrong:** A repeating 2 s main-run-loop timer compares `Vault.changes`, a counter Yab itself increments, against the last value seen.
- **When / what you feel:** Every 2 s while Sync is on, idle included. That is wasted wake-ups and battery.
- **Fix:** Post a notification, or call `SyncCenter.changed(SyncWallet.login)`, from the spot that increments `Vault.changes`, and delete the timer.
- **Effort:** S. **Confidence:** high.

### 6. Native changes journal: whole-file rewrite on main, loaded at first window
`Sources/Fast/NativeChanges.swift:92`, `:121`, `:134`, `:145-149`; `BrowserWindows.swift:248`
- **What's wrong:** Every agent-made setting, tab or space change calls `save()` twice (in `prepare` and `update`). Each save re-encodes all receipts and writes `native-operations.json` atomically on the main thread. Receipts carry "whole-space before/after snapshots" (`:128`), so the file can reach many MB. The file is decoded synchronously the first time a window registers, which is on the launch path.
- **When / what you feel:** Each agent action that changes settings or tabs, plus launch once the file is large. Agent actions get slower as the history grows. See bug A for the hard stop.
- **Fix:** Keep only the last N receipts (for example 200) or the last 7 days, drop snapshots once a receipt is no longer undoable, and write off the main thread with a debounce.
- **Effort:** S. **Confidence:** high.

### 7. Sync "take" passes decode whole collections on the main thread, some twice
`Sources/Fast/SyncChats.swift:404`, `:410` (with `SyncOpen.swift:16`); `SyncTasks.swift:27`; `SyncAssistantApprovals.swift:19`; triggered from `SyncCenter.swift:724-726` (every 5-minute device refresh) and `:1893-1906`
- **What's wrong:** `takeSends` runs `journal.all(SyncChats.send)` twice: once inside `takeOpenRequests`, then again for its own loop. The task and approval passes each read their whole collection. Each `journal.all` is a `queue.sync` from the main thread, so it can also block behind a background reconcile that holds the journal queue.
- **When / what you feel:** On every delivery that touches those collections, and every 5 minutes from `refreshDevices`, even when idle. Main-thread stalls grow with the tombstones from finding 2.
- **Fix:** Read `send` once and pass it to both passes. Run the scans on the sync queue and hop to main only to act. Query only live, undone records in SQL.
- **Effort:** S. **Confidence:** high.

### 8. Session-cookie keeper pulls every full cookie jar every ~30 s while browsing
`Sources/Fast/KeptCookies.swift:104-120`, `:65-87`
- **What's wrong:** Any cookie change in any persistent WebKit store arms a 30 s timer. The timer calls `getAllCookies` on every store, which is an XPC round trip with the whole jar per space, only to keep the session cookies. Analytics cookies change on nearly every page, so this is effectively continuous.
- **When / what you feel:** About every 30 s while using WebKit tabs: CPU in the WebKit network process and some main-thread work.
- **Fix:** Lengthen the interval while the app is active (2-5 min) and keep the immediate saves on sign-out and quit. Or skip the sweep when the last fingerprint is unchanged and the trigger came from a non-sign-in host.
- **Effort:** M. **Confidence:** medium.

### 9. `Journal.reconcile` loads the "shown" table twice and takes a write lock even when nothing changed
`Sources/Fast/SyncShapes.swift:118`, `:124-125`; `Sources/SyncKit/Journal.swift:151-152`, `:881`
- **What's wrong:** `reconcileVisits` calls `journal.shown(visit)`, which decodes every shown row, and then `reconcile(shown: true)` decodes them all again. With pending deletions it runs reconcile twice, so up to 3 decodes of shown and 2 of records. Every reconcile also opens `BEGIN IMMEDIATE` even when it writes nothing.
- **When / what you feel:** Every 30 s flush with Sync on. This makes finding 1 worse.
- **Fix:** Let `reconcile` accept a preloaded `base` and do one combined pass. Start with a plain read and upgrade to a write transaction only when there is something to save.
- **Effort:** S. **Confidence:** high.

### 10. Journal prepares a new SQLite statement for every row
`Sources/SyncKit/Journal.swift:923-933`, `:935-955`
- **What's wrong:** `run` and `rows` call `sqlite3_prepare_v2` and `finalize` on every call. That includes the per-record `INSERT ... ON CONFLICT` inside the reconcile and receive loops. YabStore's `SQLiteConnection` already caches statements (`YabStore/SQLite.swift:103`), but SyncKit can't depend on YabStore.
- **When / what you feel:** Big receives and initial syncs, and every reconcile that changes many records.
- **Fix:** Add a small statement cache to Journal, copying the `reused` pattern from YabStore.
- **Effort:** S. **Confidence:** high (gain is modest).

### 11. Sync counts decode the whole journal just to count
`Sources/Fast/SyncCenter.swift:1485-1500`
- **What's wrong:** `count` calls `living()` on 12 collections, which JSON-decodes every record (tombstones included) only to call `.count`.
- **When / what you feel:** While Settings › Sync is open, after each flush or delivery. It runs off the main thread, but it burns CPU.
- **Fix:** Use a SQL `COUNT(*)`. That needs an `alive` column, which finding 2 also wants.
- **Effort:** S (after finding 2). **Confidence:** high.

### 12. `Store.testing` reruns `ProcessInfo.environment` on every call, including per keystroke and per frame
`Sources/YabStore/Store.swift:19-23`; hot callers: `App.swift:2225` (every keyDown), `Stage.swift:1845`, `:1892`, `:1898` (every step of the sidebar slide and resize)
- **What's wrong:** `testing` is a computed `var`. Each read builds a fresh environment dictionary and reads `Bundle.main.executablePath`. There are 771 call sites.
- **When / what you feel:** On every key press and every animation frame of the sidebar slide. Each read costs microseconds, so you won't feel it, but it is pointless work.
- **Fix:** Make it `public static let testing: Bool = { ... }()`. The same applies to `measuring`.
- **Effort:** S. **Confidence:** high (impact is small).

### 13. Two log files grow without limit
`Sources/YabStore/LaunchJournal.swift:20` (`launches.jsonl`); `Sources/Fast/AppKitExceptionLog.swift:50` (`crash.log`; `Crashes.swift:244` says "the file only grows")
- **What's wrong:** Both append and never rotate. `LoadFailureLog.append` (`LoadFailureLog.swift:37`) already rotates at 1 MB.
- **When / what you feel:** Every launch, every quit, every core restart, and every exception AppKit reports. Disk use creeps up, and `crash.log` can grow fast if something throws in a loop.
- **Fix:** Route both through `LoadFailureLog.append`, or a shared rotating appender.
- **Effort:** S. **Confidence:** high.

### 14. Relaunch waiter polls every 50 ms although it already observes termination
`Sources/YabUpdate/Relaunch.swift:234-239`
- **What's wrong:** It sets up KVO on `isTerminated` and also reschedules `check()` every 50 ms until the deadline.
- **When / what you feel:** Only during update and relaunch, so the effect is minor.
- **Fix:** Keep the KVO observation plus one deadline timer, and drop the 50 ms loop.
- **Effort:** S. **Confidence:** high.

## Bugs spotted

### A. Agent native changes stop working for good after 2,048 operations
`Sources/Fast/NativeChanges.swift:117`
- **What's wrong:** `prepare` throws `journal_full` once `receipts.count >= 2048`, and nothing ever removes receipts: there is no prune, trim or `removeAll` outside the failure rollback at `:121`. From then on, every agent request to change a setting, tab or space fails, across relaunches, until someone deletes `native-operations.json` by hand.
- **When / what you feel:** Once Yab's agents have made about 2,048 native changes, they silently can't change settings, tabs or spaces anymore.
- **Fix:** On load and on each append, drop finished receipts that are older than N days or beyond the newest N. Keep only the ones still undoable or with an `unknown_outcome`.
- **Effort:** S. **Confidence:** high.

## Dead code and duplication

- `Vault.refresh()` is an empty function (`Sources/Fast/Vault.swift:562`), still called at every launch from `Links.applicationWillFinishLaunching` (`Sources/Fast/Links.swift:323`).
- Three separate append-to-log implementations: `LoadFailureLog.append` (rotates), `LaunchJournal.record` (raw `open`/`write`, no rotation) and `AppKitExceptionLog.record` (FileHandle, no rotation).
- `Sources/SyncKit/Journal.swift:891-955` reimplements bind/run/rows/exec that `Sources/YabStore/SQLite.swift` already has (with statement reuse). It's separate because SyncKit doesn't depend on YabStore, so a shared tiny SQLite helper target would remove the copy.
- The pattern `Store.testing && ProcessInfo.processInfo.environment["YAB_…"]` is repeated at hundreds of sites (for example `Stage.swift:769-772`, `ChromiumPage.swift:1416`, `DownloadFolder.swift:104`). A cached `Store.testEnv(_:)` would cover all of them, and it fits with finding 12.
- `SyncCenter.takeSends` and `takeOpenRequests` each scan the same `send` collection (`SyncChats.swift:404-410`, `SyncOpen.swift:16`).
