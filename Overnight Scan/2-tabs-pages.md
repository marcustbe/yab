# Overnight scan 2: tabs and page loading

Scope: `Sources/Fast` files starting with Tab, Page, Web, Boost, Shield, Live, Player, Stage, Reader, Site, Link. Read-only scan, nothing built or run. Most of the per-navigation path (PageScripts.fit, Boosts.attach, held KVO writes, scroll relay, PageStills budget) is already well tuned. What's left is mostly repeated probes after every load, a few main-thread stalls, and small unbounded dictionaries.

## 1. Summary

- Every WebKit page load runs up to 5 tone looks (a 7.5 KB script, a snapshot, sometimes a second snapshot and a retry) and re-sends the 31 KB reader script. Both also run on every SPA URL change and in background tabs.
- Hover link cards parse up to 600 KB of HTML with about 20 regex passes on the main thread. One WebKit page (Twitch or a YouTube live stream on stock CEF) wakes every WebKit copy of his extensions for the rest of the session.
- Wake and ⌃Tab read sleep pictures from disk on the main thread. Every Chromium tab still builds a full WebKit configuration it never uses.

## 2. Findings

### 1. Tone looks repeated about 5 times per load, background tabs included
`Sources/Fast/Tab.swift:1033` (`retoneAsItSettles`), `Sources/Fast/Tab.swift:990` (`retone`). Called from `Browser.swift:10480-10481` on every WebKit finish, from `Tab.swift:5214` on every URL change (pushState included) and from `Tab.swift:5035-5036` when site-tone.js reports a change.
- **What's wrong:** one immediate look plus looks at 0.4, 1, 2 and 3.5 s. Each look evaluates the 7.5 KB `site-tone.js` probe (`Design.swift:22`), takes a 16 px snapshot, and takes a 384 px snapshot when the probe names no color. A read that disagrees with the last one schedules one more retone 0.18 s later. Nothing checks whether the tab is on screen.
- **When it runs:** every WebKit page load and every SPA navigation (YouTube, X, Gmail) in every tab, including ones loading behind. You feel it as CPU and web-process work on each load, worst when many tabs load at once (session restore, opening folders).
- **Fix:** for a tab not in a window, do one look and skip the settle series. Do one look when the tab is selected. For the visible tab, stop the series once two reads agree.
- Effort M. Confidence: high that it runs this often, medium on the size of the cost.

### 2. Link hover card parses up to 600 KB of HTML on the main thread
`Sources/Fast/LinkCardLoad.swift:93` and `:124` call `LinkSummary.read(html)` (`Sources/Fast/LinkSummary.swift:23-53`) inside a `@MainActor` class.
- **What's wrong:** `read` is `nonisolated` but is awaited on the main actor. It runs up to 16 case-insensitive meta regex scans, a title regex, 4 `(?is)` strip passes and 3 more replace passes over a document of up to 600 KB.
- **When it runs:** every link card that has to load (each new hovered link). On heavy pages it is a visible hitch while the pointer moves.
- **Fix:** `let page = await Task.detached { LinkSummary.read(html) }.value`.
- Effort S. Confidence high.

### 3. Reader check re-sends the 31 KB reader script on every load and URL change
`Sources/Fast/Tab.swift:870-881` (`weighReadable`), `Sources/Fast/Reader.swift:40` (`readableWhenReady = script + …`, where `script` is lines 54-679, about 31 KB).
- **What's wrong:** each check sends the whole reader library through `callAsyncJavaScript`. The IIFE returns early when `__yabReader` already exists, but the 31 KB still crosses IPC and is parsed each time.
- **When it runs:** 0.5 s after every load ends (`Tab.swift:5242`) and 1 s after every URL change (`Tab.swift:5218`), in every tab. SPA sites pay it on each in-app navigation.
- **Fix:** first send a tiny `window.__yabReader ? … : 'missing'` call, and send the library only when it answers `missing`. Or inject the library once per document as a main-frame user script in the yab world.
- Effort S. Confidence high.

### 4. One WebKit page wakes all WebKit extension copies for the whole session
`Sources/Fast/Tab.swift:2256` calls `Extensions.webKitPageMade()` (`Sources/Fast/ExtensionSignIns.swift:162-175`).
- **What's wrong:** with Chromium as the default, WebKit extension copies rest. The first WebKit page built through the standard factory launches every one of them, with a second background worker each, and nothing ever puts them back to rest.
- **When it runs:** on his setup, the built-in stock-CEF rule sends twitch.tv to WebKit, and a YouTube live stream falls back to WebKit too. One such visit starts WebKit copies of all ~14 extensions until quit. You feel it as memory and idle CPU, plus duplicate reminders and syncs.
- **Fix:** rest them again when the last WebKit page closes. Or wake only for WebKit pages that are not codec or DRM fallbacks, or only the extensions whose content scripts match the site.
- Effort M. Confidence medium. It runs as described; whether this tradeoff was intended is unclear.

### 5. Every Chromium tab builds a full WKWebViewConfiguration
`Sources/Fast/Tab.swift:2117-2121` (init: `madeConfiguration = configuration ?? Web.configuration(shy:)` unless `later` is passed), `Sources/Fast/Tab.swift:197-285` (`Web.configuration`), and `Sources/Fast/LinkCardLoad.swift:20` (builds one even for a Chromium hover tab).
- **What's wrong:** a tab whose engine is Chromium still gets a WebKit configuration with the extension controller attached, ad-block rule lists (`ExtensionRules.give`), the LocalNetwork rule list, the Diary scheme handler and Writing Tools setup. It never makes a WKWebView from it.
- **When it runs:** every new Chromium tab (⌘T, link to new tab, hover card warm tab). It costs main-thread time on open and holds UI-process objects for each tab.
- **Fix:** when `engineKind == .chromium`, take the `laterStore` path (`laterStore = Spaces.store(for:)`) so the configuration is built only if a WebKit page is actually made. `store` already falls back to it.
- Effort M (check `store` and `configuration` callers on Chromium tabs). Confidence medium.

### 6. Waking a tab and opening ⌃Tab read sleep pictures on the main thread
`Sources/Fast/Tab.swift:4012-4016` (`lookAtPicture`: `Data(contentsOf:)` then `NSImage(data:)`), called from `wake()` at `Tab.swift:4336` and from `glance()` at `Tab.swift:3965`, which `Switcher.swift:119` calls for every visible tile each time ⌃Tab opens.
- **What's wrong:** a full-window JPEG of a few hundred KB is read and then decoded lazily on first draw, all on the main thread.
- **When it runs:** clicking a sleeping tab (the cover shows straight away), and each ⌃Tab open, once per sleeping tile. You feel it as a short hitch on switching to a sleeping tab or opening the switcher.
- **Fix:** keep a small decoded thumbnail in memory for ⌃Tab. For wake, decode with `CGImageSourceCreateThumbnailAtIndex` off the main thread (`Tab.disk`) and show the cover when it is ready.
- Effort M. Confidence medium.

### 7. Finding a page's tab scans every tab on every mouse move and blocked load
`Sources/Fast/WebKitBrowser.swift:467-471` (`tab(for:)`) and `Browser.swift:9981` (`tab(owning:)`), called from `WebKitBrowser.swift:359` (mouse moves over an element) and `:462` (each blocked load).
- **What's wrong:** each lookup scans `tabs`, then `outside`, then `parkedTabs`. An ad-heavy page triggers hundreds of blocked-load callbacks, each with a full scan, and mouse moves over the page trigger one each.
- **When it runs:** constantly while the pointer is over a page, and during loads. It is small per call and grows with tab count.
- **Fix:** `(webView as? PageView)?.stateEvents as? Tab` is O(1). The tab is already set as `stateEvents`, as `VideoOpening.swift:123` uses it. Fall back to the scan only for DocumentPiP.
- Effort S. Confidence high (low impact).

### 8. Shield rewrites its quiet-site table to UserDefaults on nearly every navigation
`Sources/Fast/Shield.swift:324-341` (`tune`), `:405-413` (`keep`), `Sources/Fast/QuietSites.swift:57-74`.
- **What's wrong:** `visit` updates `last` on every page, so `keep()` re-encodes all up to 400 sites (with their key arrays) and writes them to `Store.settings` at most every 2 s, even when only a timestamp changed.
- **When it runs:** throughout normal browsing in WebKit tabs. It adds JSON encoding on the main thread and a growing prefs plist for cfprefsd to persist.
- **Fix:** write only when `quiet`, `keys`, `never` or `visits` change, or move the table to its own file written on a background queue.
- Effort S. Confidence medium (low impact).

### 9. Chromium script arming reads chromium-tips.js from disk every time
`Sources/Fast/PageScripts.swift:394` (`PageScript.load("chromium-tips")`), plus `PageFonts.read()` decoded twice per call (`PageScripts.swift:51` via `list` and `:369`).
- **What's wrong:** `PageScripts.chromium` runs on each `scripts.prepare`: every cross-site navigation in a Chromium tab (`ChromiumPage+Scripts.swift:65-71`), every new Chromium tab, and every boost or curtain change. Each run does 2 `fileExists` checks, a file read and a JSON decode on the main actor.
- **When it runs:** every cross-site navigation in a Chromium tab. A small cost each time.
- **Fix:** make the tips registration a `static let`, and read the fonts once per call.
- Effort S. Confidence high (low impact).

### 10. Yab's own site gets a new Dress script object on every arm, so all scripts are re-sent
`Sources/Fast/PageScripts.swift:81` calls `Dress.script(...)` (`Sources/Fast/Dress.swift:125-128`), which returns a new `WKUserScript` each call.
- **What's wrong:** `PageScripts.fit` compares scripts by object identity. A fresh object means a full `removeAllUserScripts` and re-add of every script on each navigation to Yab's own site, including darkreader's 358 KB when dark pages are armed. This undoes the fast path the file's header describes.
- **When it runs:** only on Yab's own site.
- **Fix:** `made("dress", source) { … }`, like the other per-input scripts.
- Effort S. Confidence high (rare).

### 11. LinkCard load polls every 120 ms and waits at least 360 ms after the load finishes
`Sources/Fast/LinkCardLoad.swift:73-80` and `:98-106` (two copies of the same loop).
- **What's wrong:** the card waits for three polls with "finished and not loading" before reading the page, up to 12 s in total. A page that is already done still waits about 360 ms.
- **When it runs:** every link card that loads. You feel it as card latency.
- **Fix:** act on the navigation-finished and loading-false events and wait out one short quiet window (for t.co-style script redirects) instead of polling. Merge the two copies.
- Effort M. Confidence medium.

### 12. BoostServices ticks every 60 s forever, even with no service plugins
`Sources/Fast/BoostServices.swift:31-37` (started by `Boosts.init` through `reconcile()`).
- **What's wrong:** an endless `Task.sleep(60)` loop runs whether or not any boost has a `service`.
- **When it runs:** always, which means an idle wake every minute.
- **Fix:** start the loop only when an enabled record has `plugin.service`, and cancel it in `reconcile` when none is left.
- Effort S. Confidence high (low impact).

### 13. Boosts.navigated creates an ISO8601DateFormatter per boost per page load
`Sources/Fast/Boosts.swift:789`.
- **What's wrong:** a new formatter for each enabled boost with checks on the site, on every page finish (`Browser.swift:10485`). Formatters are expensive to create.
- **Fix:** use a `static let` formatter, or build the day key from `Calendar` components.
- Effort S. Confidence high (low impact).

### 14. PageStills.epochs only ever grows
`Sources/Fast/PageStills.swift:426-427`.
- **What's wrong:** `forget(owner)` does `epochs[owner, default: 0] += 1`, which adds an entry for every owner. Every commit makes a new history-still owner UUID (`Tab.swift:3237`) that is later forgotten, so this gains one entry per navigation, plus one per tab id.
- **When it runs:** every navigation. It is a small leak that grows over long sessions.
- **Fix:** remove the entry in `forget` when nothing is pending for that owner, or use one global capture counter that each request remembers.
- Effort S. Confidence high (low impact).

### 15. Per-tab and per-host dictionaries never cleared
- `Sources/Fast/Unbreak.swift:89-131`: `blockedOn` and `watches` are keyed by tab id and never removed when a tab closes. `Tab.close()` (`Tab.swift:4512`) doesn't tell Unbreak.
- `Sources/Fast/Tab.swift:1242` and `:1086`: `Tab.shades` gains one entry for every host ever seen, for the whole run.
- **Fix:** add `Unbreak.shared.closed(tab)` to `Tab.close()`, and cap `shades` (an LRU of a few hundred).
- Effort S. Confidence high (low impact).

### 16. `webKitOnly(...)` on a Chromium tab builds a string and hashes it on every call
`Sources/Fast/WebKitOnly.swift:10-14`, hit from hot paths such as `Tab.scrolled` (`Tab.swift:3549`), `navigationCommitted` (5 calls) and `loadAndVerify`.
- **What's wrong:** for Chromium tabs every call builds `engine + ":" + feature` and does a `Set.insert`, just to log once.
- **When it runs:** every scroll report (up to 10 a second) and every commit in Chromium tabs.
- **Fix:** check `engineKind != .webKit` first and return nil, or key the set by a static feature enum.
- Effort S. Confidence high (low impact).

### 17. Trace arguments built even when tracing is off
`Sources/Fast/Tab.swift:2319`, `:2326`.
- **What's wrong:** `OpenTrace.mark("build.process \(OpenTrace.process(web))")` interpolates, and does KVC on `_webProcessIdentifier`, before `mark` checks `on`.
- **When it runs:** every WebKit page build.
- **Fix:** make the parameter `@autoclosure`, or guard with `if OpenTrace.on`.
- Effort S. Confidence high (low impact).

## 3. Bugs spotted

### Dia tab import hangs 20 s and imports nothing for large sessions
`Sources/Fast/TabImport.swift:737-751`.
- **What's wrong:** osascript's stdout goes to a `Pipe` that is read only after the process exits. Output over the pipe buffer (about 64 KB, a few hundred tabs with titles) blocks osascript on write. The loop then waits the full 20 s, terminates it and returns nil.
- **When it runs:** Bring In from Dia with a large session. The import silently fails after a 20 s wait.
- **Fix:** read the pipe while the process runs (`readabilityHandler`, or `readDataToEndOfFile()` on a background queue) and only then check the deadline.
- Effort S. Confidence medium-high.

### LinkFolders name cache evicts random entries, not the oldest
`Sources/Fast/LinkFolders.swift:226`.
- **What's wrong:** `known.suffix(300)` on a `Dictionary` keeps an arbitrary 300 (dictionary order isn't insertion order), so recent folder names can be dropped and asked for again.
- **Fix:** store a timestamp per entry, or keep an ordered key array.
- Effort S. Confidence high.

## 4. Dead code and duplication

- `Sources/Fast/LinkCardLoad.swift:72-80` and `:98-106`: the same settle-poll loop twice (see finding 11).
- `Sources/Fast/BoostServices.swift:72-77` and `Sources/Fast/BoostToolRuntime.swift:27-32`: the same "load a CSP blank page, poll every 20 ms until the meta tag exists" loop and the same `export` stripping regex, copied. A shared helper that waits for `didFinish` would replace both.
- `Sources/Fast/Curtain.swift:36-39` (`host(of:)`) is identical to `Sources/Fast/PageScripts.swift:33-36` (`host(of:)`).
- `Sources/Fast/PageScripts.swift:363-369`: `chromium()` calls `list(for:)` (all WebKit scripts, `SiteItems` template work included) and then keeps only an allow-list. Building the Chromium list directly would skip the throwaway work.
- Test-only `LinkGap.cut(...)` checks sit on hot paths: up to 3 set lookups plus a string concat per KVO write in `held()` (`Tab.swift:3121`), and about 15 per WebKit page build and arm. They're cheap, but they're clutter on the hottest code.
