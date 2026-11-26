# Overnight scan 1: engine layer (Chromium*, Engine*, YabCore)

## Summary

- The helper's window poll runs at 10 Hz for as long as any Chromium tab exists, because on stock CEF no tab ever counts as "hosted". Each tick walks every tab's whole view and layer tree on Chromium's UI thread. This is the biggest idle CPU and battery cost found.
- Before every WebKit page load, the code waits on two helper round trips plus a rebuild of the whole extension catalog (disk reads in the helper, then a JSON hash in the app), even when no extension changed.
- The page-to-app message channels do more work than needed: every page message gets a reply round trip, every pointer move creates about 5 Tasks, and every helper message goes through a JSON decoder that throws on most values.

## Findings

### 1. Helper window poll never slows down on stock CEF
`YabCore/src/core.mm:1559` (also `:1470` PollLayers, `:1461` PublishWindowSurface, `:526` Context)
- **What's wrong:** `PollBusyReason` returns `"unhosted-window"` for any tab without `externallyHosted`. On the official CEF that flag is always false, because `YABCORE_EXTERNAL_HOST` is 0 (`core.mm:84`). So the poll never drops from 0.1 s to 1 s. Each tick, for every tab (hidden and sleeping ones included, and helper tabs too), it does the following:
  - re-conceals the window
  - runs `Context()`, a recursive walk of the window's views and layers that builds an NSDictionary per CALayerHost
  - JSON-encodes a state dictionary to compare with the last one
  - walks all of `NSApp.windows`
- **When / what you feel:** about 10 times a second, forever, whenever Chromium has any tab. With 30 tabs that is about 300 tree walks a second on the thread that also handles Chromium input and navigation. You'd feel it as idle CPU, battery drain and input jitter.
- **Fix:** On stock CEF, drop `unhosted-window` as a busy reason once a tab's window and context are known, or poll only the visible tab fast. Cache the context id until a window notification arrives.
- **Effort:** S · **Confidence:** high

### 2. Every WebKit main-frame navigation waits on the extension catalog
`Sources/Fast/ChromiumDRMExtensions.swift:339`, `:362`, `:366`; `YabCore/src/ext_bridge.inc:234`; caller `Sources/Fast/WebKitBrowser.swift:152`
- **What's wrong:** `prepare(url)` runs inside WebKit's navigation-policy decision. Each time, it does three things:
  - It calls `ext.bridge.catalog`. The helper evaluates `chrome.developerPrivate.getExtensionsInfo` in its hidden page, then, on its main thread, lists folders and reads plus parses every extension's `manifest.json` and locale `messages.json`.
  - It converts the result with JSONEncoder → JSONSerialization and SHA-256s the whole catalog (`revision`).
  - It sends a second round trip, `ext.bridge.unregister`.
  
  All of this happens before `decide(.allow)`.
- **When / what you feel:** on every link click or typed address in a WebKit tab once Chromium has been used. It adds two serial IPC trips plus disk work to the time before the request even leaves, and grows with the number of extensions.
- **Fix:** Cache the catalog and its revision per session. Refresh only on extension install, remove or enable events (the helper already knows about these). Skip `unregister` when the tab registered no frames, or fold it into the first `register`.
- **Effort:** M · **Confidence:** high

### 3. Extension storage sweep opens hidden Chromium tabs every 20 s
`Sources/Fast/ChromiumExtensionSync.swift:64` (sweeper), `:515` (crossEach); `Sources/Fast/ChromiumExtensionStorage.swift:79`, `:274-286`
- **What's wrong:** While any WebKit extension context is running, a loop runs every 20 s (300 s otherwise). On the main thread, for each enabled extension, it reads the shadow JSON file, lists 3 LevelDB folders and stats 6 files. For every extension whose storage moved, it builds a full hidden `Tab` with a ChromiumPage (profile.open, tab.create, scripts.install and the rest), loads `manifest.json`, polls `isLoading` every 100 ms, then crosses the storage. Extensions that write storage constantly (ad blockers, Grammarly-style tools) trigger this every pass.
- **When / what you feel:** periodic CPU spikes and a renderer start and stop every 20 s while browsing, plus main-thread disk IO each pass.
- **Fix:** Keep one hidden extension page per profile alive while sweeping, or cross storage through the existing extension bridge worker. Do the stamp checks off the main thread. Wait for the load with a continuation instead of polling.
- **Effort:** M · **Confidence:** medium (how often it fires depends on how often extensions write)

### 4. Every page-to-app relay message costs a reply round trip
`Sources/Fast/ChromiumPage+Scripts.swift:337-342`; `YabCore/src/scripts.inc:52-62` (bridge), `:305-310` (bindingCalled)
- **What's wrong:** The Chromium relay bridge turns every `postMessage` into a promise with a 20 s timer. The app must answer each one: the helper sends a `script.relay` event, Swift converts JSONValue → JSONEncoder → JSONSerialization, hands it to the receiver, then spawns a Task. That Task calls `endpoint()`, sends a `scripts.reply` request, and the helper runs `Runtime.evaluate` in the page to resolve the promise. This happens even for fire-and-forget receivers such as scroll position, icons or link hover. Separately, the helper finds the frame by scanning all of the tab's contexts linearly for each message.
- **When / what you feel:** up to 10 times a second while scrolling (ScrollRelay), plus every icon, image or hover message. That is roughly double the IPC and an extra script evaluation in the page compared with WebKit, where these messages cost nothing extra.
- **Fix:** Mark plain-receiver names in the bridge so they resolve at once and keep no pending entry, and have Swift skip `scripts.reply` for them. Index contexts by (session, id).
- **Effort:** S · **Confidence:** high

### 5. Cross-site Chromium navigations are held for a script refresh that usually changes nothing
`Sources/Fast/ChromiumPage+Scripts.swift:65`; `Sources/Fast/ChromiumPage+Policy.swift:87`, `:147`
- **What's wrong:** `arm()` treats any change of host as a script change and queues `refreshFeatureScripts`. Because the queue tail changed, `answerAction` is "armed". The navigation held in the helper (shield.inc) then waits for all earlier queued work, including replies to streamed mouse input, plus `prepare()`, with a 120 ms cap. For most sites `prepare()` then finds `registrations == installed` and sends nothing.
- **When / what you feel:** clicking a link to another site in a Chromium tab can add up to 120 ms before the request leaves, most noticeably when the renderer is busy.
- **Fix:** In `arm()`, build the registrations (or a cheap key: CSS, dark arming, chat-busy site, Dress) synchronously. Queue the refresh, and so hold the navigation, only when they differ from what is installed.
- **Effort:** S-M · **Confidence:** medium

### 6. Pointer moves aren't coalesced, and each one creates about 5 Tasks
`Sources/Fast/ChromiumPage.swift:2130` → `:477` (enqueueStreamingInput); `YabCore/Client/Sources/YabCoreClient/Client.swift:311`, `:318`, `:325`
- **What's wrong:** Every `mouseMoved` sends an `input.send` request. Per move, that means:
  - submission, reply and tail Tasks
  - a UUID and a fresh JSONEncoder
  - a timer Task sleeping 20 s that is then cancelled
  - a `wrote(id)` actor hop
  - a JSONDecoder reply on the way back
  
  Moves still waiting to be written aren't replaced by newer ones.
- **When / what you feel:** at 60-120 Hz whenever the pointer moves over a Chromium page. That's steady CPU while hovering, and a lag when the helper is busy.
- **Fix:** Replace a queued but unsent `mouseMove` with the latest one. Skip the per-request timer Task and the `wrote` hop for streamed input, and reuse one encoder.
- **Effort:** M · **Confidence:** high (on cost), medium (on how much it matters)

### 7. Every helper message is decoded through a chain of failing `try?` decodes
`YabCore/Client/Sources/YabCoreClient/Protocol.swift:8-15`; `Client.swift:197`
- **What's wrong:** `JSONValue.init(from:)` tries Bool, Double, String and Array before Object. In JSONDecoder each miss throws a `DecodingError` with a coding path and a message string. So every object node costs 4 thrown errors, every string 3, every number 1. A fresh JSONDecoder is also made per message.
- **When / what you feel:** on every event and reply (page.state, layer.changed, relay messages, cookie and extension lists, accessibility trees). It's the main CPU cost of the wire on the client actor, and it grows with payload node count.
- **Fix:** Decode envelopes with JSONSerialization and convert `Any` to JSONValue by type-switching, or write a small direct parser. Keep one encoder and decoder per client.
- **Effort:** S · **Confidence:** high (that it's waste), medium (on size)

### 8. A new Chromium tab makes 5-7 serial round trips before its first navigation
`Sources/Fast/ChromiumPage.swift:332-375`; `Sources/Fast/ChromiumPrivateProfiles.swift:76`; `Sources/Fast/SitePermissions.swift:207`
- **What's wrong:** `endpoint()` awaits these one after another:
  - `profile.open`, sent for every tab even when the profile is long open
  - permission apply
  - `tab.create`
  - tab-group sync
  - `scripts.install` (plus `scripts.define` the first time)
  - `media.mute`
  - `tab.resize` and `tab.visible`
  
  Only then does `tab.navigate` go. The order on the wire is already guaranteed, so most of these don't need to wait for the previous reply.
- **When / what you feel:** the time to first paint of every new Chromium tab or popup, multiplied by helper main-thread latency when it's busy (for example during session restore).
- **Fix:** Remember opened profiles per connection and skip `profile.open`. Send the install, mute and geometry requests together (async let, or send without awaiting) and await them as a group before navigating.
- **Effort:** M · **Confidence:** medium

### 9. The cookie bridge reads WebKit cookies one path at a time, and its path set never shrinks
`Sources/Fast/ChromiumDRMCookies.swift:363`, `:893`, `:975`; `Sources/Fast/ChromiumSwitchCookies.swift:83`
- **What's wrong:** Every frame or redirect hop adds its URL path to `paths[host]`. That set is never trimmed and is re-sorted on each reconcile. Each reconcile then awaits `httpCookieStore.cookies(for:)` one by one for up to 32 paths (32 serial XPC calls to WebKit's network process), and does it twice when something was written. Most cookies are scoped to `/`, so nearly all of those reads return the same cookies.
- **When / what you feel:** every 3 s for hosts open in both engines, every 15 s for 12 Chromium hosts in turn, and about 1 s after every Chromium page finishes loading. That's background CPU and XPC churn on the main actor, plus memory that grows over a long session.
- **Fix:** Read once (`/` plus the distinct paths of cookies already in the ledger, or a single `allCookies` filtered per pass), or run the reads in parallel. Keep `paths` as a capped LRU.
- **Effort:** S · **Confidence:** medium

### 10. The script bundle identity re-encodes about 1 MB and hashes it on every install
`YabCore/Client/Sources/YabCoreClient/ScriptBundles.swift:20`; `Client.swift:262`
- **What's wrong:** Every `scripts.install` call JSON-encodes the full script array with sorted keys and SHA-256s it to find the bundle. The registrations are almost always the same few sets.
- **When / what you feel:** on every new Chromium tab and every script refresh. That's a few ms of encode and hash per tab, more during session restore with many tabs.
- **Fix:** Compute the identity in `ChromiumScripts` from stable per-script ids (or cache it by `registrations`) and pass it in.
- **Effort:** S · **Confidence:** medium

### 11. A page snapshot is taken after every load and every tab switch, mostly unused
`Sources/Fast/ChromiumPage.swift:1461` (pictureSoon; called from `:1122` page.finished and `:1455` viewDidUnhide)
- **What's wrong:** 1.5 s after each load and each unhide, it requests a 312-wide `page.snapshot`: a compositor readback, an image over the wire, and a decode. The result, `lastPicture`, is only a fallback in `Tab.swift:3952`/`:3965`, behind `PageStills`, which already keeps the last frame when a page is left.
- **When / what you feel:** a GPU readback and IPC transfer after every Chromium page load and tab switch.
- **Fix:** Take it only when PageStills has no picture for the tab, or take it at hide time with the existing leaving picture.
- **Effort:** S · **Confidence:** medium

### 12. Chromium permissions rescan all of UserDefaults per new tab and after any settings write
`Sources/Fast/SitePermissions.swift:111`, `:207`, `:261`
- **What's wrong:** `wanted()` copies `Store.settings.dictionaryRepresentation()` and walks every key. It runs on every new Chromium tab's `endpoint()` (in its serial chain), and 30 ms after any write to Store.settings anywhere in the app, while the helper is connected.
- **When / what you feel:** main-thread work on new tabs, and after unrelated settings writes.
- **Fix:** Cache the table and invalidate it only when keys with the relevant prefixes change. On `opened` for a profile already brought up to date, skip the work.
- **Effort:** S · **Confidence:** medium

### 13. The certificate chain is fetched after every HTTPS load
`Sources/Fast/ChromiumPage+Tools.swift:10`; `Sources/Fast/ChromiumPage.swift:1120`
- **What's wrong:** Each `page.finished` sends `page.certificate`, base64-decodes the chain and builds a `SecTrust`. That trust is only needed when the site-info or lock UI opens.
- **When / what you feel:** one extra round trip plus Security framework work per Chromium page load.
- **Fix:** Fetch it lazily when `serverTrust` is first read.
- **Effort:** S · **Confidence:** high

### 14. The helper polls for the DevTools agent instead of waiting for it
`YabCore/src/scripts.inc:328-348`
- **What's wrong:** `ScriptWithAgent` reschedules itself every 5 ms, then every 50 ms after 1 s, until `domainsReady`. Each new tab's `scripts.install` sits behind this.
- **When / what you feel:** up to 50 ms extra on a new tab's first load when the renderer is slow, which is exactly when the Mac is already loaded.
- **Fix:** Keep a list of waiters on the Tab and resolve it where `domainsReady` is set.
- **Effort:** S · **Confidence:** high

### 15. Wire buffers memmove the rest of the buffer after every write or frame
`YabCore/src/transport.mm:65`; `YabCore/Client/Sources/YabCoreClient/Socket.swift:311`
- **What's wrong:**
  - Helper: after each 256 KB `write`, `Flush` shifts the remaining output down. A 4 MB snapshot reply moves about 32 MB on Chromium's UI thread.
  - Client: `readReady` calls `removeSubrange(...end)` per frame, shifting the rest of the buffer each time.
- **When / what you feel:** snapshots, extension file reads and other big replies.
- **Fix:** Keep a read or write offset and compact once per drain.
- **Effort:** S · **Confidence:** high (that it's waste), medium (on size)

### 16. Hidden extension pages and side panels poll every 100 ms for load
`Sources/Fast/ChromiumExtensionStorage.swift:283`; `Sources/Fast/ChromiumSidePanel.swift:454`
- **What's wrong:** Both loop over `events.finished` with 100 ms sleeps, even though `ChromiumSidePanel.Events` already sees `.finished` and `.failed`.
- **When / what you feel:** up to 100 ms added to opening a side panel's options and to each storage crossing.
- **Fix:** Resume a continuation from `Events` instead of polling.
- **Effort:** S · **Confidence:** high

### 17. The engine-switch storage carry polls `scripts.status` every 15 ms
`Sources/Fast/EngineStorageCarry.swift:450-460`
- **What's wrong:** It waits for the Chromium side's document by asking for the full context list every 15 ms, each time a round trip that returns every context.
- **When / what you feel:** during an engine switch that carries localStorage or IndexedDB, which you're waiting on.
- **Fix:** Wait for `page.committed`/`page.finished` on that helper tab, then read the status once.
- **Effort:** S · **Confidence:** medium

### 18. The DevTools frontend is polled every 400 ms while it's open
`Sources/Fast/ChromiumDevTools.swift:128-138`
- **What's wrong:** A loop evaluates `readState` in the frontend every 400 ms (every 80 ms until ready) for as long as the DevTools card is up, only to learn its panels.
- **When / what you feel:** background CPU while DevTools is open.
- **Fix:** Have the frontend script post a relay message when its panels change.
- **Effort:** S · **Confidence:** medium

### 19. Tab-group publish is O(n²) over openers
`Sources/Fast/ChromiumTabGroups.swift:80`
- **What's wrong:** For each tab that has an opener, it runs a linear `all.first(where:)` over the window's tabs. This runs on every selection or order change.
- **When / what you feel:** small, but it scales with tab count. It's skipped on stock CEF today and returns with patched CEF.
- **Fix:** Build an id → tab dictionary once per pass.
- **Effort:** S · **Confidence:** high

### 20. The socket file is polled every 2-5 ms while the helper starts
`Sources/Fast/ChromiumProcess.swift:98`, `:275`
- **What's wrong:** It busy-waits with `fileExists` and a sleep until `core.sock` appears, for up to 120 s.
- **When / what you feel:** CPU wakeups during launch, which is already the busiest moment.
- **Fix:** Watch the directory with a DispatchSource (vnode write), or retry `connect` on a backoff.
- **Effort:** S · **Confidence:** medium (the cost is small)

## Bugs spotted

### B1. The cookie scope keeps the alphabetically first 32 paths, not the shortest
`Sources/Fast/ChromiumSwitchCookies.swift:83`
- **What's wrong:** The comment says "a long list keeps "/" and the shortest ones", but `sorted().prefix(32)` keeps the lexically first ones. A host with more than 32 seen paths (which grow forever, see #9) drops later-sorting paths. Cookies scoped to those paths then fall outside `covers()` and stop being synced in either direction.
- **When:** a long session on a site with many distinct paths, after browsing it in Chromium.
- **Fix:** Sort by length, then by value, or better, derive the scope from the cookie paths in the ledger.
- **Effort:** S · **Confidence:** medium

### B2. A relay message without a handler leaves its promise to time out
`Sources/Fast/ChromiumPage+Scripts.swift:336`
- **What's wrong:** When no branch matches, `receive` returns without `scripts.reply`. The page's bridge keeps the pending entry for 20 s and then rejects with "Relay timed out". If more than 128 such messages arrive within 20 s, every relay on that page starts failing with "Too many relay requests" (`scripts.inc:60`).
- **When:** any relay name in `featureRelays` that the tab doesn't route (for example during a teardown race or for a name with no receiver).
- **Fix:** Always answer: reply null in the fall-through branch, or resolve fire-and-forget names in the bridge (see #4).
- **Effort:** S · **Confidence:** medium

## Dead code and duplication

- **Duplicate helper launch:** `ChromiumProcess.startAhead` (`ChromiumProcess.swift:80-111`) and `connection()` (`:234-288`) repeat the temp-dir creation, `configure`, run, socket-wait loop (2 ms vs 5 ms) and `connect`. One shared function would do.
- **JSONValue ↔ Foundation conversions:** 29 places in 10 files do `JSONSerialization.jsonObject(with: JSONEncoder().encode(value))`, and the reverse through JSONDecoder, for example `ChromiumPage+Scripts.swift`, `ChromiumDRMExtensions.swift:125/565/619` and `ChromiumPage.swift:1727`. Private `JSONValue` helper extensions also exist in `ChromiumPage+ContextMenu.swift:5`, `NativeGroupApproval.swift:3` and `NativeGroupSnapshot.swift:4`. One shared `JSONValue.foundation` / `init(foundation:)` would replace all of them and halve their cost.
- **Duplicate load-wait polling** for a hidden extension page: `ChromiumExtensionStorage.swift:274-290` and `ChromiumSidePanel.swift:451-460`, the same pattern over the same `Events` type.
- **Opt-in "spike G" native extension windows:** `YabCore/src/extensions_native.h:7` (`YAB_CEF_EXTENSION_WINDOWS=1`), its branch in `core.mm:1441`, and the `nativeExtensions` paths in PollLayers and PollBusyReason. These are off unless the environment variable is set, so they are likely dead in production.
- **Sleeping Tasks that are never cancelled:**
  - `EngineStorageCarry.within` (`EngineStorageCarry.swift:337`) leaves its timeout Task sleeping after the work finishes.
  - `ChromiumConsent` (`:104`) keeps a 120 s Task per consent even after it's answered.
  
  They're harmless but pile up.
