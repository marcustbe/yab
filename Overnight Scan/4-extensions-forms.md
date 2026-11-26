# Overnight scan 4: extensions, user scripts, forms and autofill

Scope: `Sources/Fast` files starting with Extension, Extensions, Userscript, Form, Field, Password, Wallet, plus the page scripts they inject (`Resources/PageScripts/forms.js`, `wallet-forms.js`, `snippets.js`). ChromiumDRMExtensions skipped as asked. Read-only; nothing built or run.

Context that shapes the ranking: with Chromium on, the WebKit extension engine (`Extensions.swift`, `ExtensionShims.swift`, `ExtensionNative.swift`, `ExtensionRules.swift`) rests until a WebKit page is seen (`Extensions.restsForChromium`, `ExtensionSignIns.swift:134`), and extensions adopted into Chromium stay asleep there. So those files are a cold path for Marcus. The forms scripts and userscripts run on every page in both engines.

## 1. Summary

- The sign-in script reruns its whole field scan and posts a message to Yab on every keystroke in any text box on any page (forms.js). On Chromium tabs that message also crosses processes. A guard that wallet-forms.js already has would fix most of it.
- Each time the caret enters an empty form or address box, Yab reads every saved address from the Keychain on the main thread, one call per address, and it does this twice.
- Userscript URL matching compiles every `@match` regex again on each call, including on each keystroke in the ⌘L/⌘T field. On WebKit tabs, every `WKUserScript` ever made is kept for the life of the app.

## 2. Findings

### 1. Sign-in script rescans the form and posts to Yab on every keystroke in any `<input>`
`Resources/PageScripts/forms.js:947` (input listener), `:936` (`moved`), `:822` (`caret`)
- **What's wrong:** In the main frame, any `input` event that isn't in a code box calls `moved()`. That calls `caret(false)` on the next frame. `caret` always posts, because the "nothing changed" check only applies when `scrolled === true`. For an `<input>`, `caret` runs `pair()`. `pair()` calls `component()`, which walks up the DOM and runs `querySelectorAll('input')` on each ancestor. It then runs `lone()`, which calls `pair()` a second time, and then `codeRow()`, `freshPassword()`, `labels[0].innerText` and `getBoundingClientRect`, which force style and layout. Then it builds the JSON and sends a `focus` message. On the native side, `FormRelay` sets about 20 Tab properties and calls `onField`.
- **When it runs / what you feel:** On every keystroke (at most one per frame) in search boxes, chat inputs, the GitHub or Jira filter, and any other text box on any page, in both engines. On Chromium tabs, each message is an IPC hop from the renderer to the helper to Yab. You feel it as typing lag and extra CPU on large DOMs.
- **Fix:** Copy the guard from wallet-forms.js `moved()` (`if (!said) return`): rerun `caret` on input only when the caret is in a sign-in or code box (`saidBox || hung`). Also skip the post whenever `words === said`, not only on scroll.
- Effort S. Confidence high.

### 2. Every focus into an empty form or address box reads all saved addresses from the Keychain on the main thread, twice
`Sources/Fast/WalletKeep.swift:162`, `Sources/Fast/FormFill.swift:138`, `Sources/Fast/Wallet.swift:418`
- **What's wrong:** `Wallet.addresses()` does one `SecItemCopyMatching` for the list, plus one more per address to read its secret data. `walletField` calls it for an address box. `formPlan`'s completion calls it again only to compute `hasAddress: !Wallet.addresses().isEmpty`. It also runs for plain form boxes (`group == .form`). Nothing is cached. Wallet.swift's own comment says "the keychain answers one caller at a time".
- **When it runs / what you feel:** Each time you click or Tab into an empty box of a contact, sign-up or checkout form. With several saved addresses, that is a few to tens of ms of Keychain round-trips on the main thread per box, so tabbing through a form hitches.
- **Fix:** Pass `!addresses.isEmpty` (or an attribute-only count with no secret reads) into `formPlan`. Cache `Wallet.addresses()` in memory, clear it on save or forget, and do the first read off the main thread.
- Effort S. Confidence high.

### 3. Userscript URL matching compiles every regex again on every call, including per keystroke in the field
`Sources/Fast/Userscript.swift:195` (`matches`), caller `Sources/Fast/UserscriptBench.swift:20` (`userscriptRows`, per keystroke via `Browser.offers`)
- **What's wrong:** `matches(_:)` rebuilds `runs`, which turns every `@match`, `@include`, `@exclude` and `@exclude-match` into a regex string. It then builds a new `NSRegularExpression` for each one. `Userscripts.on(url)` does this for every enabled script.
- **When it runs / what you feel:** On each keystroke in ⌘L/⌘T once 2 or more characters are typed. Also on every GM API call (`call`, line 737), once per open tab on each `GM_setValue` (line 756), and in the Userscript views. With a few scripts that list dozens of `@match` lines, that is hundreds of regex compiles per keystroke on the main thread.
- **Fix:** Compile once per script and revision: keep `[NSRegularExpression]` for include and exclude in `Userscripts`, keyed by id, and rebuild it in `reload` and `store`.
- Effort S. Confidence high.

### 4. WebKit tabs keep every userscript `WKUserScript` ever made, and each `GM_setValue` makes a new one
`Sources/Fast/Userscripts.swift:77` (`everMadeScripts`), `:561-572` (`userScript`)
- **What's wrong:** The cache key includes `valueTurns`, which `GM_setValue` increments. The next navigation that arms a WebKit tab builds a new `WKUserScript` with the full script, its `@require` files and all stored values as JSON (up to 5 MB). Each one is appended to `everMadeScripts` and never removed. The list exists only so `ObjectIdentifier`s stay unique.
- **When it runs / what you feel:** A script that saves state on each page (watched lists, settings, counters) leaks one full copy of its source and values per WebKit navigation for the life of the app. Memory grows on long sessions (Twitch and YouTube live run on WebKit).
- **Fix:** Tag Yab's scripts by a marker in the source (`/* yab-userscript: id */` is already the first line) or keep a weak set, instead of keeping strong references to every script ever made. Keep only the current `made[...]` entries.
- Effort M. Confidence high (mechanism). Impact depends on WebKit use.

### 5. Each Chromium script prepare rebuilds every userscript's full source and rescans each one with regexes, then usually finds nothing changed
`Sources/Fast/Userscripts.swift:617-640` (`chromiumScripts`), called from `Sources/Fast/ChromiumAddons.swift:32` and `ChromiumPage+Scripts.swift:122`. Also `Sources/Fast/Userscript.swift:117-130`
- **What's wrong:** Each prepare (page build, and every navigation to another host via `scripts.arm`) loops over every enabled userscript, with no host filter on Chromium. For each script it evaluates `inPage` and `storesValues`, plus `uses("GM_getValue")` and `uses("GM.getValue")`. That is up to 7 regex scans of the whole source, each with a newly built pattern. It then concatenates all `@require` files and `JSONSerialization`s the values into a new string. Only after that does `registrations != installed` compare the large strings and usually skip the IPC. WebKit's `attach` (line 561) also hashes each script's full source and requires with SHA-256 on every navigation (`revision`).
- **When it runs / what you feel:** Each cross-site navigation in a Chromium tab, and each tab built. With a few large scripts (jQuery requires and so on), that is several ms of main-thread work at the start of a page load.
- **Fix:** Cache `inPage`, `storesValues` and `revision` once per script (in `load`). Cache the finished `PageScriptRegistration` per (id, revision, valueTurns, profile), as `made` already does for WebKit.
- Effort S-M. Confidence medium. Cost scales with script count and size, which I didn't measure.

### 6. `GM_setValue` serializes and writes all of a script's values to disk on the main thread on every call
`Sources/Fast/Userscripts.swift:739-758`
- **What's wrong:** Each set re-encodes the script's whole value dictionary (up to 5 MB) with `JSONSerialization` and writes it with `.atomic`, synchronously on the main actor. It then walks `allTabs`, building `records(in:)` and compiling regexes (#3) for each tab to broadcast the change.
- **When it runs / what you feel:** Scripts that save in a loop or on scroll (progress trackers, "seen" markers) cause main-thread disk writes and jank, plus SSD wear.
- **Fix:** Update the in-memory value at once, but coalesce the file write (for example 500 ms) on a background queue. Precompute the matching tabs once per call using the cached regexes.
- Effort S. Confidence medium. Depends on how scripts use it.

### 7. `caret()` calls `pair()` twice, on focus and on every scroll frame while a list hangs
`Resources/PageScripts/forms.js:825` and `:156` (`lone` calls `pair()` again)
- **What's wrong:** `caret` computes `pair(el)` and then calls `lone(el)`. For an `<input>`, `lone` starts with `if (pair()) return null`, which repeats the same `component()` and `boxesIn` DOM queries. The scroll path calls `caret(true)` once per frame while a list hangs (`hung`).
- **When it runs / what you feel:** Doubles the DOM work on focus, on every scrolled frame while the account list is up, and in #1.
- **Fix:** Pass `both` into `lone` (`lone(el, both)`) and return early when it's set.
- Effort S. Confidence high.

### 8. Snippet trigger copies the whole textarea text and regex-scans it on every keystroke
`Resources/PageScripts/snippets.js:56-60` (`reading`), `:115-116` (`look`), listener `:135`
- **What's wrong:** On each `input`, `reading` does `box.value.slice(0, caret)` and `look` runs the `$`-anchored `trigger` regex over it. JS regexes scan forward from position 0, so this is O(text length) per keystroke.
- **When it runs / what you feel:** Typing in a large textarea (a long issue, an email body, a markdown editor) gets slower the longer the text.
- **Fix:** Slice only the last ~42 characters before the caret (the trigger allows at most `;` plus 40 characters).
- Effort S. Confidence high (mechanism). Impact only shows on long text.

### 9. Filled-form dots poll the layout twice a second until the form is sent
`Resources/PageScripts/wallet-forms.js:1159` (`markTick`), `:1108-1131` (`markPlace`)
- **What's wrong:** After a fill, each box gets a dot, and `setInterval(markMoved, 500)` repositions them. It reads `getBoundingClientRect` for every marked box. It stops only when the marks are gone, which happens on submit or `unmarkAll`. A filled form you leave open, or an SPA that never fires `submit`, keeps polling. In a background tab it falls back to `setTimeout(markPlace)` instead of rAF, so it keeps running there too.
- **When it runs / what you feel:** CPU and battery wakeups while idle on any tab where autofill ran.
- **Fix:** Use a `ResizeObserver` and `IntersectionObserver` on the marked boxes, plus the scroll and resize listeners already present. Pause while `document.hidden`.
- Effort S-M. Confidence medium.

### 10. Each GM call scans every tab in every window to find its own tab
`Sources/Fast/Userscripts.swift:693-699` (`tab(of:)`), `:655` (`owner(of:)`), `:688` (`allTabs`)
- **What's wrong:** Each GM message from a WebKit page runs `tab(of: message.webView)`, which builds `browser.tabs + browser.parkedTabs` for each window and scans it linearly. Chromium's `owner(of:)` does the same. `allTabs` builds and dedups the whole list again for each `GM_setValue`.
- **When it runs / what you feel:** Per GM call. It matters with large tab counts (the Arc import with about 1,400 kept rows is noted elsewhere in the code). Scripts that call GM APIs often (`GM_xmlhttpRequest`, values) add main-thread work.
- **Fix:** Look up the tab from the page or web view directly (each `PageView` or `ChromiumPage` already knows its `Tab`), or keep a small dictionary from web view to tab.
- Effort S. Confidence medium.

### 11. Command field: a link clip makes a second history query on every keystroke
`Sources/Fast/FieldPlaces.swift:1119-1120` (`ownRows`)
- **What's wrong:** When the best clipboard match is a link, `ownRows` calls `history.suggestions(for: text, limit: 5)` again only to drop a duplicate. The field has already run the history query for the same text.
- **When it runs / what you feel:** Each keystroke (3+ characters) in the field while a link clip matches. One extra history search per key.
- **Fix:** Drop the clip row after the history rows are built, using the rows already in hand.
- Effort S. Confidence medium. Small impact.

### 12. A 1-second timer runs for as long as any native-messaging host is connected (WebKit path)
`Sources/Fast/ExtensionNative.swift:310` (`Live.watch`)
- **What's wrong:** `stopOrphans` polls once per second while any `connectNative` port is open. Password managers keep that port open for the whole session.
- **When it runs / what you feel:** An idle wakeup every second whenever a WebKit-loaded manager extension (1Password, iCloud Passwords) is connected. This is cold under Chromium.
- **Fix:** Check orphans on worker start or unload and on context changes, or stretch the timer to about 30 s.
- Effort S. Confidence medium.

### 13. `sendNativeMessage` reads up to 17 manifest folders from disk on the main thread on every call (WebKit path)
`Sources/Fast/ExtensionNative.swift:65-95` (`host`), called from `send` (`:119`, `@MainActor`)
- **What's wrong:** Each one-shot native message tries 17 browsers' `NativeMessagingHosts` folders with `Data(contentsOf:)` and JSON parsing before it starts the host.
- **When it runs / what you feel:** Small per call. Extensions that ping their app often pay it every time.
- **Fix:** Cache the resolved program per (host name, extension id) and drop the entry when the host fails to start.
- Effort S. Confidence medium. Low impact.

## 3. Bugs spotted

### PAC cache reset drops the host it just worked out, and every per-host route
`Sources/Fast/ExtensionProxy.swift:241-244` (`consider`)
- **What's wrong:** `pacHosts[host] = said` runs before `if pacHosts.count > 300 { pacHosts.removeAll() }`. On the 301st distinct host the new answer is wiped. If it differs from the default, `apply(pacConfigurations())` then builds proxies without it, and every other per-host route is gone too.
- **When / effect:** For users of a PAC-based proxy extension (FoxyProxy-style), the first load of that host goes through the wrong proxy, and earlier hosts' routes reset silently.
- **Fix:** Clear before inserting, or evict the oldest entries instead of all of them.
- Effort S. Confidence high.

### Per-tab side-panel options are never cleared when a tab closes
`Sources/Fast/ExtensionShims.swift:1528-1532` (`panelTabPath` and `panelTabEnabled` written per tab id). Only cleared per extension in `Extensions.swift:1511`.
- **What's wrong:** Chrome forgets tab-specific `sidePanel.setOptions` when the tab closes. Yab keeps them until the extension unloads. That is a small unbounded growth on the WebKit path.
- Effort S. Confidence medium.

## 4. Dead code and duplication

- forms.js and wallet-forms.js each have their own shadow-root tracker (`learn`, `parent`, `boxesIn`/`fields`, `inside`/`active`, `formOf`). Each listens on the same shadow roots, so every page runs two sets of capture listeners for `focusin`, `focusout` and `input`. snippets.js has a third `inside`. Paths: `Resources/PageScripts/forms.js:44-99`, `wallet-forms.js:167-198`, `snippets.js:18-21`.
- `Userscripts.attach` (WebKit) and `chromiumScripts` (Chromium) repeat the record and trial selection, and the `storesValues || uses("GM_getValue") || uses("GM.getValue")` expression appears twice (`Sources/Fast/Userscripts.swift:557` and `:637`). One cached helper per script would serve both and fix #5.
- Three separate walks over every window's tabs in Userscripts: `allTabs` (`:688`), `tab(of:)` (`:693`) and `owner(of:)` (`:655`).
- The WebKit extension engine (`Extensions.swift`, about 5,000 lines, `ExtensionShims.swift`, `ExtensionNative.swift`, `ExtensionRules.swift`, `ExtensionTabAudio.swift`) is labelled "Legacy WebKit extension tab" throughout, and with Chromium on it stays asleep (`restsForChromium`). I didn't flag it as dead, because it still runs for WebKit pages once one is seen and for folder extensions. If Chromium becomes the only engine for extensions, it is the largest block of code that could be removed in this area.
