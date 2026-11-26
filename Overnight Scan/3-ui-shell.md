# Overnight scan 3: window and UI shell

Scope: Sources/Fast files starting with Browser, Window, Float, Column, Side, Split, Space, Omnibox, Welcome, Settings, Keymap, Place(s), Glance, Selection, plus Sources/YabDesign. Read-only, nothing built or run.

## 1. Summary

- This area is already well tuned: most hot paths have `MainBudget` spans, debounces, cached lookups and bench counters. Most of what's left is small per-keystroke waste in the address bar.
- Biggest wins: (1) stop rebuilding every folder, space and dev-tool "menu target" on each keystroke when More Commands is off; (2) stop asking a floating video's page for subtitles 5 times a second when subtitles are off; (3) Settings search runs up to 3 full, uncached searches per keystroke.
- One real duplication: the SwiftUI sidebar's drag code (`Side.swift`) and the AppKit column's (`ColumnDrag.swift`) are near line-for-line copies. The SwiftUI one is now only a fallback behind a switch.

## 2. Findings (best first)

### 1. Address bar rebuilds every menu target per keystroke, then throws most away
`Sources/Fast/Browser.swift:7484`, `Sources/Fast/MenuCommandTargets.swift:67-205`
- **What's wrong:** `guess()` calls `MenuCommands.targets(in:)` on every keystroke. That builds a `MenuCommandTarget`, with closures and interpolated title/alias strings, for every space (switch/move), every folder (rename, customize, new inside, toggle, ungroup, live-folder rows), every other window and every dev-tools pane. Only at the end does it filter by `prefs.menuCommands || everyone.contains(...)`. With More Commands off (the default: `store.bool(forKey:)`), the folder-toggle, customize and dev-panel rows are built and then dropped. Each target left is then scored with `matchesExactly` (normalizes title and every alias) plus `Wording.score` on a freshly joined string. `matchesExactly` runs twice per target (once for `exactTarget`, once inside `score`). `calledByName` (`Browser.swift:8009`) rebuilds the whole list a second time in the same keystroke.
- **When it runs / what you feel:** Every character typed in the address bar, unless the text already reads as an address. Cost grows with folders × spaces × windows. With a few dozen folders it is a visible slice of the per-key budget.
- **Fix:** Check the `menuCommands`/`everyone` filter inside `add()` before building anything. Cache the list for one field session (invalidate on folders/spaces/windows revision). Pre-normalize titles and aliases once. Pass the `menuTargets` already built into `calledByName`.
- **Effort:** S (filter early, reuse list) / M (session cache). **Confidence:** high that it runs per keystroke; medium on size.

### 2. Floating video asks the page for subtitles 5×/s even with subtitles off
`Sources/Fast/Float.swift:749-762`, `Sources/Fast/Browser.swift:3109`
- **What's wrong:** While a video floats (PiP-style Floater, not hidden or parked), a 0.2 s repeating timer calls `onWords`, which runs `Isolate.run("words", on: tab.page)`. That is a JavaScript round trip into the WebContent process. It still runs when the user has turned subtitles off (`wordsOff`, where the answer is thrown away) and after `controls.heard` is already true.
- **When it runs / what you feel:** For the whole time a video floats: 5 IPC + JS evaluations a second, on top of the 0.5 s ticker. Battery and CPU while watching.
- **Fix:** Skip the call when `wordsOff && controls.heard`. Otherwise back off to about 1 s until words first appear, then go back to 0.2 s.
- **Effort:** S. **Confidence:** high.

### 3. Address bar walks all bookmarks and all tabs in every window per keystroke, re-splitting the query for each
`Sources/Fast/Browser.swift:7457-7463`, `Sources/Fast/SavedPageMatch.swift:5-30`, `Sources/Fast/Browser.swift:7938-7995`
- **What's wrong:** `savedPageRows` recurses through every bookmark and runs `URL(string:)`, `Bookmark.keepable`, and `Wording.split` of title and host for each one. `SavedPageMatch.matches` also re-splits and lowercases the typed text once per bookmark. `openPageMatches` does the same for every tab of every window, plus every parked space's tabs, building `label + title + homeTitle` and `Address.pretty(url)` per tab. Right before this, `history.keep(bookmarks:revision:)` already gives History an indexed copy of the bookmarks.
- **When it runs / what you feel:** Every keystroke. Small for Marcus's 61 bookmarks. It grows linearly and becomes noticeable with thousands of bookmarks or hundreds of tabs.
- **Fix:** Split the query once and pass the tokens in. Keep a per-bookmark-revision array of pre-split (title, host, url, key). Or let the bookmark search go through the History index that `keep` already builds.
- **Effort:** M. **Confidence:** high it runs per key; medium on felt impact.

### 4. Settings search: up to 3 full, uncached searches per keystroke
`Sources/Fast/SettingsWindow.swift:1455`, `:1505`, `Sources/Fast/SettingsIndex.swift:575-600`, `:33-35`, `:40-43`
- **What's wrong:**
  - `SettingsSidebar.body` runs `SettingsResult.search(model.search)`. `onChange(of: search)` runs it again. Its `model.pick(best)` changes `page`, which re-runs `body` and a third search.
  - Each search filters the full item list once per page (`all.filter { $0.page == page }` inside the page loop: pages × items).
  - `SettingsItem.score` builds a new `SettingsMatch.Prepared` for each item every time: two `localizedString` lookups, folding and splitting. `Prepared` exists precisely to be built once ("for a thing scored at every key"); `SettingsPage` caches its own, but items don't.
  - `SettingsItem.all` re-filters the keymap index, calling `MailExperiment.enabled()` (a UserDefaults read) per item.
- **When it runs / what you feel:** Typing in Settings' search field, about 400 items × 3. Possible lag per key in Settings.
- **Fix:** Cache a `Prepared` per item (static, keyed by id + language) and group items by page once. Memoize the last `(query, results)` in `SettingsModel` so `body`, `onChange`, `submit` and `move` share one search. Read `MailExperiment.enabled()` once per call.
- **Effort:** S. **Confidence:** high.

### 5. `Shortcut.titles` copies a ~100-entry dictionary and reads UserDefaults on every lookup
`Sources/Fast/Keymap.swift:1087-1098`, used at `Keymap.swift:1617`, `:1820`, `Query.swift:321`, `Hotkeys.swift:236`
- **What's wrong:** `titles` is a computed `static var`. Each access reads `sidebar`/`manner` from UserDefaults and copies `fixedTitles` to change two entries. `Keymap.valid(_:for:)` uses it only as a membership test (`titles[action] != nil`). `rebuild()` → `resolveAll` → `valid` runs for every action, and `others.contains { Shortcut.titles[$0] != nil }` copies it per element.
- **When it runs / what you feel:** At launch (the `keymap` startup stage), on every shortcut change, and in the command title of Close Tabs Above/Below while typing. Small but pure waste on the launch path.
- **Fix:** Add `static let titled = Set(fixedTitles.keys)` for membership tests. Only build the dictionary where the two layout-dependent strings are actually shown.
- **Effort:** S. **Confidence:** high (impact low).

### 6. Selection commands poll the agent every 100 ms instead of observing it
`Sources/Fast/SelectionCommands.swift:1166-1183`, `:1108-1110`
- **What's wrong:** `ask()` loops `while session.state.live`, sleeping 100 ms and re-reading `session.result`. Every streamed chunk and the final answer arrive up to 100 ms late, and the loop spins for up to 60 s. The comment says this is on purpose ("read, not watched, so nothing redraws for every word"). A continuation resumed from the session's own update point would get the same coalescing with no fixed delay. Separately, the Purchases context waits in 250 ms steps (up to 10 s) for `book.version` to change.
- **When it runs / what you feel:** Every selection command or ⌘J "ask" on selected text: up to 100 ms extra before the answer shows as finished, and a 10 Hz wakeup while it runs.
- **Fix:** Have `Agents.Session` call a callback on result or state change and coalesce to the next runloop turn or display frame. Give `Purchases.refresh` a completion handler instead of polling `version`.
- **Effort:** M. **Confidence:** medium (it depends on how Session publishes changes).

### 7. Fixed delays before typing a filled-in value and handing focus back
`Sources/Fast/Places.swift:2030-2047`
- **What's wrong:** `type(_:into:origin:)` waits a fixed 80 ms before giving the page first responder and inserting text. `handBack` waits a fixed 50 ms. These are guesses at "the field has gone"; a slow frame can still beat them, and on a fast machine they are pure latency.
- **When it runs / what you feel:** Each fill from the field's Passwords/Cards/Addresses places: a short but noticeable pause before the text lands.
- **Fix:** Do it on the field's dismissal callback, or on the next runloop turn after the window has made the page first responder, instead of a timed guess.
- **Effort:** S. **Confidence:** medium.

### 8. Actions page scores every command twice per keystroke
`Sources/Fast/Browser.swift:7343-7366`
- **What's wrong:** `actionRows` computes `command.score(words, in:)` for every available command to sort them. It maps them to rows, then computes `score` again for every row to merge with page matches and targets. It also calls `MenuCommands.targets(in:)` (finding 1).
- **When it runs / what you feel:** Typing on the compact card's Actions page. Small.
- **Fix:** Keep the `(command, score)` pairs from the first pass.
- **Effort:** S. **Confidence:** high (impact low).

## 3. Bugs spotted

### B1. `ActionIcons.inky` cache is keyed by an object's address without holding the object
`Sources/Fast/Places.swift:2160-2185`
- **What's wrong:** The "dark icon" answer is cached in `dark[ObjectIdentifier(image)]`, but the image isn't retained. After an icon is freed, a new `NSImage` at the same address gets the old answer, so a light icon could be drawn on a light plate or the other way round. The dictionary also never shrinks. `MenuMark.picture` (`YabDesign/Glyphs.swift:887`) does this correctly by storing the source and checking `hit.source === icon`.
- **When it runs:** Field rows and glance cards in dark mode (`FieldViews.swift:1087`, `Glance.swift:2023`, `SkillSettings.swift:297`).
- **Fix:** Store `(weak or strong source, Bool)` and check identity, or key by a stable string (the site or file path the icon came from). Cap the dictionary's size.
- **Effort:** S. **Confidence:** medium (the wrong result needs address reuse; the unbounded growth is certain).

### B2. `FieldRequest.shown` keeps a closed window's entry
`Sources/Fast/Browser.swift:7781`, `:7810`, `Sources/Fast/FieldRequest.swift:122`
- **What's wrong:** It is a static dictionary keyed by `ObjectIdentifier(browser)`, cleared only on the next `guess()` of the same window. A window closed with requests showing leaves its entry behind, and a later Browser allocated at the same address would read it. This only applies with the experimental Actions in the Field turned on.
- **Fix:** Clear the entry when the window goes (`BrowserWindows` close or `letGo`), or store it on the `Query` object.
- **Effort:** S. **Confidence:** medium.

## 4. Dead code and duplication

- **Two sidebar implementations:**
  - `Side.swift` (`SideBar`, SwiftUI rows, `rowPages`, `KeptPage`, `rowsScroll`) is gated behind `!ColumnKit.on`. `ColumnKit.on` defaults to true, and the doc comment says the SwiftUI column stays "for a release behind the switch".
  - Its drag/fold logic (`sink`, `glide`, `spring`, `refold` at `Side.swift:1643-1730`) is a near-identical copy of `ColumnDrag.swift:1303-1400`: same 0.16/0.3/0.35/0.6 s timings and the same landing math.
  - Any fix to drag behavior has to be made twice or the fallback drifts. Once the AppKit column has shipped a release, remove the SwiftUI row path. `SideBar` itself is still used by `Peek.swift:159` for the floating column, so keep the shell and drop only the rows and their drag code.
- `ColumnKit.cut` (`YAB_COLUMN_CUT`), `ColumnPages.untold`/`unlaid`, `YAB_OLD_FOLLOW`, `YAB_NEXT_TICK` and similar A/B switches are test-only (`Store.testing`) branches spread through `Side.swift`, `ColumnPages.swift` and `SpacePager.swift`. They're cheap at runtime, but each one doubles a code path. Worth pruning once the measurements they backed are recorded.
- `Shortcut.titles` vs `Shortcut.titles(sidebar:)`: two ways to get the same labels, one reading UserDefaults and one taking prefs (`Keymap.swift:1087-1098`). Callers mix them (`Query.swift:321` vs `:380`).
- `SettingsSidebar` and `SidebarSearch` each call `SettingsResult.search` on their own (`SettingsWindow.swift:1455`, `:1505`, `:1529`, `:1532`). These are four call sites for one result (see finding 4).
