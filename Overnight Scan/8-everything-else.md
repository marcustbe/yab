# Overnight scan 8: everything else

Area: `Sources/Fast/*.swift` outside the other agents' prefixes (History, Diary, Lights/Brim, Hotkeys, Query, Stuck, Blockers, Icons, Clipboard, Session, Garbage, Calls, Dev*, Bench*…), plus `Package.swift` and `build.sh`. Read-only; nothing built or run.

## 1. Summary

- Every page visit costs more than it should in the background: a heavy "what does this page say" script runs in the page 1.5 s after it lands (even when its result is thrown away), the diary does a full-table scan of its search index, and History rewrites its whole JSON file and rebuilds its whole search index. Title changes repeat the last two every 2 s per tab.
- With the sidebar hidden (⌘S), on the right, or in full screen, every window polls the pointer 30 times a second, forever, even with Yap in the background. Closed windows keep their pollers too.
- Yap itself is built file-by-file (no whole-module optimization), so all of its Swift runs slower than the release build would.

## 2. Findings

### 1. The diary's page-reading script runs on every visit and costs O(divs × paragraphs)
`Sources/Fast/DiaryPage.swift:150`, script at `Sources/Fast/DiaryPage.swift:191`
- **What's wrong:** 1.5 s after every page lands, and after every SPA address change (`noticeMove`), `DiaryPage.reading` runs in the page. It walks up to 4,000 `div`/`section`s. For each one it runs `querySelectorAll('p')` and reads `innerText` of every `<p>` inside it, so nested containers count the same paragraphs again and again. It also runs `querySelectorAll('a')` per element, then `innerText` of the winner. `innerText` forces style and layout. The script runs even when `wantsText` said no (text read in the last 6 h): the text is thrown away and only `og`/`secret` are used.
- **When it runs / what you feel:** On by default (`diary.text` defaults to true). It runs on every visit to a long article, a feed, Gmail or YouTube. It blocks the page's main thread for tens to hundreds of ms right after load, so scrolling or typing in a page that just loaded can hitch.
- **Fix:** Skip the script when `!wanted` and no picture is due, or send a cheap script for just `og`/password. Rewrite the prose pick as one pass: sum each `<p>`'s `textContent` (no layout) into its ancestors, then take the best.
- **Effort:** S · **Confidence:** high

### 2. Diary search index: every visit and title change does a full scan of the FTS5 table
`Sources/Fast/Diary.swift:296` (also `:289`, `:318`)
- **What's wrong:** `words` is an FTS5 table with `key UNINDEXED`. `DELETE FROM words WHERE key = ? AND kind = 0` can't use an index, so SQLite reads every row of the table. That table holds a name row plus up to 12 passages for every page ever visited (13k+ pages for Marcus). `name()` runs on every visit (`write`) and every `retitle`. `read()` does the same for passages.
- **When it runs / what you feel:** Every page load, plus every 2 s for each tab whose title keeps changing (unread counts, clocks, chat apps; throttled at `Browser.swift:7290`). It runs off the main thread, but it is steady CPU and disk work that grows with history, costs battery, and delays other diary work queued behind it.
- **Fix:** Keep a normal side table `(key, kind, rowid)` with an index and delete by `rowid`, or use an external-content FTS5 table keyed by `pages.rowid`. Also skip `name()` when the title didn't change.
- **Effort:** M · **Confidence:** high

### 3. History rewrites its whole file and rebuilds its whole index on every visit and title change
`Sources/Fast/History.swift:186` (didSet), `:547` (scheduleIndex), `:1648` (save), `:1659` (persist)
- **What's wrong:** Any change to `visits` rebuilds the full search index off the main thread: `makeIndex` sorts every entry and builds a dictionary of title prefixes. 1.5 s later the save JSON-encodes every visit and rewrites `history.json` atomically. `recordNow` changes two rows (the page and its site's root), so each visit triggers two didSets. `retitle` from the 2 s title throttle (`Browser.swift:7290`) triggers it all again. History has no age limit, so both costs keep growing. Also, while a snapshot is being encoded or indexed, the next main-thread change has to copy the whole dictionary (copy-on-write).
- **When it runs / what you feel:** Every page load, plus every ≤2 s per tab with a changing title. Battery and SSD writes while idle-but-open, and the field's results lag a little behind each rebuild.
- **Fix:** Store visits incrementally: the diary's SQLite already holds `pages(key,url,title,count,last)`, so History could live there or in an append-only log. Update the index in place for a changed title or a single row instead of rebuilding it. Add an age or row cap.
- **Effort:** M–L · **Confidence:** high (that it happens), medium (exact ms)

### 4. 30 Hz pointer polling in every window while the sidebar is hidden, on the right, or in full screen
`Sources/Fast/Lights.swift:1089` (watch), `:1033` (rewatch)
- **What's wrong:** `Brim.watch()` starts a 1/30 s repeating timer with no tolerance, plus a global and a local `mouseMoved` monitor. It runs whenever `sidebar && (sideShut || flank == .right)`, `stripAway`, or full screen is true. Nothing pauses it while Yap is in the background, the window is minimized, or the window is hidden behind others. Each tick wakes the main run loop (and the Watchdog observer with it).
- **When it runs / what you feel:** Constantly, for each window, after ⌘S hides the column. That is 30 wakeups a second at idle, per window, which costs battery and keeps the CPU from idling.
- **Fix:** Tick only while the pointer is within a few dozen points of a reveal edge, or while the menu bar is down in full screen; otherwise wait for `mouseMoved`. Stop when the app is inactive and the pointer isn't over the window. Give the timer a tolerance.
- **Effort:** M · **Confidence:** high

### 5. Brim objects are never released: closed windows keep their 30 Hz timer and global monitor
`Sources/Fast/Lights.swift:860-864`
- **What's wrong:** `Brim.kept` is a static `[ObjectIdentifier: Brim]` that is only ever added to. Brim holds its window weakly, but its own timer, monitors and seven NotificationCenter blocks stay alive. A window closed while its sidebar was hidden leaves its 30 Hz timer and global mouse monitor running for the rest of the session. Each tick then does `guard let window … else { cancelRest(); return }`. See also the bug in section 3.
- **When it runs / what you feel:** Every window closed with the column hidden. Idle CPU keeps creeping up over a long session.
- **Fix:** Watch the window's `willCloseNotification` in Brim: call `stopWatching()`, remove the observers, and remove the entry from `kept`.
- **Effort:** S · **Confidence:** high

### 6. Yap is built without whole-module optimization and as a testable debug plan
`build.sh:226-232` (and `Package.swift`)
- **What's wrong:** The plain `./build.sh` that produces `/Applications/Yap.app` uses `BUILD_CONFIG=debug` with `-Xswiftc -O` in `.build/dev-optimized`. That is optimized, but compiled one file at a time: the 1,100-file `Fast` module gets no cross-file inlining or generic specialization. Every `MainBudget.chunk`, `Hangs.measure`, small getter or generic helper in another file stays a real call. SwiftPM's debug plan also builds testable modules by default, which blocks some dead-code removal and inlining.
- **When it runs / what you feel:** Everything in the app, all the time: typing in the field, layout, sidebar work, history search. The release WMO build is usually noticeably faster on Swift-heavy paths.
- **Fix:** Build the copy that gets installed to /Applications with `YAB_WMO=1` (already supported by `build.sh`). Keep the incremental plan for quick dev iterations. Add `YAB_WMO=1` to the Chromium build recipe in `Context Profile.md`.
- **Effort:** S (longer build) · **Confidence:** medium (that it's slower; not measured here)

### 7. History is read and decoded on the main thread the first time anything touches it
`Sources/Fast/History.swift:1539` (load), `:172` (`History.profile`)
- **What's wrong:** `History.shared` and `History.profile(_:)` call `load()` from `init`. That is `Data(contentsOf:)` plus a `JSONDecoder` of the whole history (13k+ visits with dates and per-space dictionaries), then `keyPorts`, all synchronous on the main actor. The first touch is the first page commit, a tab's title fallback (`Tab.swift:2092`), the field, or the launch's icon pass.
- **When it runs / what you feel:** Once per launch, and once per extra profile the first time it is used, on the path to the first page or the first keystroke. A multi-MB file can take a visible fraction of a second.
- **Fix:** Start decoding on a background queue at launch (like `LaunchWarm`), and let the main thread wait only if it needs History before the decode is done. Or move History to SQLite (see 3).
- **Effort:** S–M · **Confidence:** medium (that it falls inside launch; the synchronous decode itself is certain)

### 8. Opening any menu re-reads the whole defaults domain and walks the menu bar about 60 times
`Sources/Fast/Hotkeys.swift:80` (didBeginTracking observer), `:188` (refresh), `:218-220`, `:308`
- **What's wrong:** `Hotkeys.refresh()` runs on every `NSMenu.didBeginTrackingNotification`: the menu bar, every right-click context menu (pages included) and popups. It also runs on every app activation, and 0.5 s after any `UserDefaults` change at all, such as a sidebar drag writing `sidebar.width`. Each run:
  - copies the whole persistent domain twice with `persistentDomain(forName:)`. `Store.settings` is `.standard`, so that is every Yab setting.
  - for each of the ~60 `Hotkeys.items`, recursively walks the entire main menu comparing bridged `item.title` strings.
- **When it runs / what you feel:** At the moment a menu opens, on the main thread. Every context menu opens a few ms later than it needs to.
- **Fix:** Re-read App Shortcuts only on `com.apple.KeyboardShortcutsChanged`, on activation, or when `NSUserKeyEquivalents` changed. Build one `[title: NSMenuItem]` map per walk instead of walking once per title. Drop the menu-tracking trigger, or limit it to the main menu.
- **Effort:** S · **Confidence:** medium-high

### 9. The command field normalizes the typed text about 200 times per keystroke
`Sources/Fast/Query.swift:1047` (score in:), `:1029` (matchesExactly), `:996` (normalizedName), `:1064`
- **What's wrong:** For each of the 213 `Command`s, `score(_:in:)` calls `matchesExactly(text, in:)`. That builds a 9-element array literal and runs `normalizedName(text)` on the same typed text (lowercase, replace, two trims, split, join). Then `score(_:expanded:)` lowercases and trims it again, runs `matchesExactly` again (another `normalizedName`), and `Prepared.score` lowercases it once more. Some cases also normalize `title(in:)` each time. The callers in `Browser.actionRows` (`Browser.swift:7352`, `:7362`) score every command twice per key.
- **When it runs / what you feel:** Every key typed in the field. Roughly 1,000 small string allocations per key, a slice of the per-key budget.
- **Fix:** Normalize the needle once per key into a struct, and pass it into `score`. Hoist the 9-command set to a `static let Set`. Reuse the scores from the first pass in `actionRows`.
- **Effort:** S · **Confidence:** high (repeat work); medium (size of the win)

### 10. Settings › Privacy re-reads every extension's manifest several times per redraw
`Sources/Fast/Blockers.swift:117` (`installed`), used at `Sources/Fast/SettingsCorePages.swift:800`
- **What's wrong:** `Blockers.installed` is computed: for each installed extension that isn't a known blocker, `isBlocker` reads and parses `manifest.json` from disk, and for DNR extensions also scans their rule files. The Settings body calls `blockers` three times per evaluation.
- **When it runs / what you feel:** Each redraw of that Settings page, on the main thread. Small with 14 extensions, but it is disk work inside a SwiftUI body.
- **Fix:** Cache `isBlocker` per `(id, version)` and clear the cache on install, update or remove.
- **Effort:** S · **Confidence:** high

### 11. Three stuck-page timers per window, one of them every 5 s even with no agent tabs
`Sources/Fast/Stuck.swift:206`
- **What's wrong:** `watchForStuck()` runs per `Browser` (per window) and starts timers at 60 s, 5 s and 15 s. The 5 s one (`lookAtAgentPages`) walks every tab and groups them by process only to look for `worker != nil`, even when no agent is running.
- **When it runs / what you feel:** Always, per window. Small idle wakeups that add up with several windows.
- **Fix:** Start the 5 s timer when an agent takes a tab and stop it when the last one lets go. Consider one app-wide stuck watcher instead of one per window.
- **Effort:** S · **Confidence:** high

## 3. Bugs spotted

### B1. A new window can get no Brim at all (full-screen edge reveal and hidden-sidebar peek dead)
`Sources/Fast/Lights.swift:863`
- **What's wrong:** `Brim.keep` does `guard kept[ObjectIdentifier(window)] == nil else { return }`, and entries are never removed. Once a closed window is freed, a new window allocated at the same address finds the stale entry, whose window is now nil, and gets no Brim. `titleBars` in the same file already guards against this with `held.window === window`; `Brim.keep` doesn't.
- **When it runs / what you feel:** After closing and reopening windows. Occasionally a window where resting at the edge with the column hidden, or in full screen, never brings the column out.
- **Fix:** Store the window weakly in the value and replace the entry when `kept[id]?.window !== window`, and remove entries on close (see Finding 5).
- **Effort:** S · **Confidence:** medium (depends on address reuse, which is common for same-size objects)

### B2. `DiaryPage.noted` and `DiaryPage.counted` grow with every tab ever opened
`Sources/Fast/DiaryPage.swift:177-180`
- **What's wrong:** Both are static and keyed by tab id, and entries are never removed when a tab closes.
- **When it runs / what you feel:** A small leak over a long session: one URL per tab.
- **Fix:** Clear both entries when a tab is closed.
- **Effort:** S · **Confidence:** high

## 4. Dead code and duplication

- `History.retitle(_:title:)` (`Sources/Fast/History.swift:718`) and `History.retitle(_:_:)` (`:916`) are the same function twice. Each caller uses a different one (`Browser.swift:10503`, `:7295`).
- History is stored twice. `history.json` (History) and `diary.sqlite` `pages` (Diary) both record every visit with key, URL, title, count and last visit, written from the same two hooks (`DiaryPage.swift:122`, `:142`). One store could serve both, which also removes the costs in Findings 2 and 3.
- `ScrollWheelGuard` (`Sources/Fast/ScrollWheelGuard.swift`) and `CursorUpdateGuard` (`Sources/Fast/CursorUpdateGuard.swift`) duplicate the same re-entry guard. Both are `@MainActor` but look up their state in `Thread.current.threadDictionary` on every scroll or cursor event; a static would do.
