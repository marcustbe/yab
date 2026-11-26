# Overnight scan 6: AI agent, chat and assistant

## Summary

1. A new chat waits for two extra CLI processes (a plan-usage check and `auth status`) before its own CLI even starts. That delay hits the time to first word.
2. Every agent step rebuilds the whole chat, moves it to the top of the chat list, fires the list's publisher and rewrites its JSON file. Every view watching `Agents.shared` redraws and the sidebar's folders are worked out again.
3. Memory tools (`memory_search`, `remember`) read every memory file on the main thread on every call. Agent sessions are never freed, so memory use and linear scans grow with uptime.

## Findings

### 1. New chats start only after two extra CLI runs, one after the other
`Sources/Fast/Agents.swift:1309` (`choose`), `Sources/Fast/Agents.swift:1322` (`signedIn`), `Sources/Fast/PlanAccounts.swift:520`
- **What's wrong:** `launch()` first awaits `choose()`. When the plan's quota is more than 5 minutes old, that spawns a full `claude -p … get_usage` process, which needs the network. Next it awaits `claude auth status` (`codex login status` for Codex), a second Node CLI start. Only then does it start the real CLI. The 429 / out-of-room path already handles a full plan after the fact (`limitHit`, `nextAccount`, around `Agents.swift:3540`).
- **When it runs:** On every new chat, and every chat revived after a relaunch, when Yab hasn't checked the quota in the last 5 minutes. You see "Starting" for one to a few extra seconds before the first token.
- **Fix:** Start the CLI right away and run the usage check in the background; the existing 429 handover covers a full plan. Cache a good `auth status` result per account for a few minutes, or rely on the CLI's own sign-in error.
- **Effort:** M. **Confidence:** high

### 2. Every agent step rewrites the chat, reorders the chat list and saves the file
`Sources/Fast/Agents.swift:795` (`changed`), `Sources/Fast/Agents.swift:691` (`updated: Date()`), `Sources/Fast/Chat.swift:318` (`Chats.keep`)
- **What's wrong:** `changed()` runs on every note, tool start, tool result and permission event. It builds a fresh `Chat` with `updated: Date()`, so the `all[index] != chat` guard in `keep` never matches. The chat is then removed and re-inserted at index 0 and `Chats.$all` fires. That redraws ChatColumn, ChatHead's unread count and PlaceViews, and `SyncCenter.swift:928` reacts too. About a second later the whole chat is JSON-encoded and written atomically: up to 500 items, tool outputs up to 20 KB each, widget code. `ChatFeed.look` then builds the same `chat(of:)` a second time.
- **When it runs:** Many times a minute during any tool-heavy task. It costs CPU and disk writes on battery, and the chat list redraws with each step.
- **Fix:** Stamp `updated` only when items, state or title really change, and compare without it. Save at structural moments (turn end, new item) rather than on every note. Reuse the `Chat` that `changed()` built in `ChatFeed`.
- **Effort:** M. **Confidence:** high

### 3. One `objectWillChange` for everything: each step invalidates every agent view and the folders
`Sources/Fast/Agents.swift:797`, `Sources/Fast/Agents.swift:835` (`touch`), `Sources/Fast/AgentFolders.swift:531`
- **What's wrong:** `Agents` is a single ObservableObject that about 25 views observe. Those include per-tab `AgentFace` (`AgentFace.swift:388`), the dock, `AgentRowView`, `FolderRow`/`FolderEnd`/`FolderPill`, Glance and the settings pages. Every `changed()`/`touch()` (plus the extra send 5.2 s after each touch) re-evaluates all of them. It also re-runs `Folders.work()`, which makes several passes over every tab (`tasks`, `nests`, `marked`, `gather`).
- **When it runs:** On every agent step, for every visible agent view, while an agent works. You'd feel it as sidebar and CPU churn with many tabs open.
- **Fix:** Publish per session (a small ObservableObject on `Session`, or keyed publishers). Have `Folders` listen only to membership and state changes, not to every note.
- **Effort:** L. **Confidence:** high (that it happens), medium (how much it costs)

### 4. Agent sessions are never freed, and every MCP attach or `yab` CLI call adds one
`Sources/Fast/Agents.swift:520` (`register`), `Sources/Fast/Agents.swift:917` (`attach`), `Sources/Fast/Mcp.swift:711`, `Sources/Fast/Mcp.swift:765`
- **What's wrong:** The comment says it outright: "Sessions are retained for the life of the process." Each outside client's first tool call creates one through `agent-attach`, including every Claude Code session that uses the yab-dev-browser MCP. So does each `yab mail …`/`yab files …` CLI call (`within` → `attach`), each routine run and each revived chat. Each session keeps up to 500 items, 400 event strings and stderr. About 48 places scan `sessions` linearly, for example `chat(of:)` (`Agents.swift:671`), which runs up to 10 times a second while a chat streams. `foremost` and `recall` scan it too.
- **When it runs:** Grows all day with agent use. Memory climbs and scans get slower the longer Yap stays open.
- **Fix:** After `agent-detach`, or once an ended session's chat is saved, drop it from `sessions`/`sessionsByID`; `revive` already rebuilds a session from disk. Keep a child→parent index instead of scanning for subagents.
- **Effort:** M. **Confidence:** high

### 5. `memory_search` reads and stems every memory file on the main thread for every call
`Sources/Fast/Memory.swift:420`, `Sources/Fast/AgentBenchMemory.swift:24`
- **What's wrong:** The handler is `@MainActor`. Each call walks the memory folder, reads every page (up to the 4 MB total limit), splits it into paragraphs and stems every word. There is no cached index. The brief tells agents to `memory_search` before asking anything, so they call it often.
- **When it runs:** Each `memory_search` from any agent; Marcus has 133+ imported notes plus a growing `episodic/`. Expect a main-thread hitch of tens of ms, more as memory grows.
- **Fix:** Run it on a background queue and cache the stemmed chunks per file, keyed by modification date.
- **Effort:** M. **Confidence:** high

### 6. `remember` reads every memory file just to add up their sizes
`Sources/Fast/Memory.swift:219`, same pattern at `Sources/Fast/MemorySettings.swift:144`
- **What's wrong:** Before each write, `Data(contentsOf:)` loads every page on the main thread only to take `.count`. It runs several times in the quiet memory turn after each chat.
- **When it runs:** Every `remember` call and every hand edit in Settings › Memory.
- **Fix:** Use the file-size resource key from the enumerator, or keep a running total.
- **Effort:** S. **Confidence:** high

### 7. The chat column polls at 10 Hz while a chat is live, including while it waits for you
`Sources/Fast/ChatColumn.swift:778`, `Sources/Fast/Agents.swift:3507`
- **What's wrong:** Claude's `text_delta` grows the item but publishes nothing, so this 100 ms timer is how streamed words reach the column. It keeps firing while the agent waits on a tool, or on your permission (`.waiting` counts as live). Each tick builds a status string that includes `tabs(of:)`, a filter over every tab (`Agents.swift:627`). `ChatFeed` also subscribes to `objectWillChange`, so it has two update paths.
- **When it runs:** For the whole life of every live chat shown in the column, including minutes spent waiting on you, so the CPU never goes quiet.
- **Fix:** Call the existing `streamChanged` (already used for Cursor, capped at 10 a second) from Claude's and Codex's text and thinking deltas, then delete the timer.
- **Effort:** S. **Confidence:** high

### 8. Fixed sleeps and polling in MCP tools slow every agent action
`Sources/Fast/McpToolsPage.swift:377` (upload 0.5 s), `Sources/Fast/McpToolsPerson.swift:97` (sign_in 0.8 s, then `wait`), `Sources/Fast/McpToolsPerson.swift:146` (card fill 0.5 s), `Sources/Fast/McpToolsTasks.swift:44` (subagent wait: polls every 1 s with `seconds: 0`)
- **What's wrong:** Fixed `usleep`s run before each snapshot. The subagent wait polls even though `agent-wait` already supports a long poll (`Agents.wait`, `Agents.swift:870`).
- **When it runs:** Each upload, sign-in and card fill, and each wait on subagents. It adds 0.5 to 1 s per call, and up to 1 s after subagents finish.
- **Fix:** Use the `settle` verb (waits for the load plus 150 ms of DOM quiet) instead of the sleeps. Long-poll `agent-wait` with a real `seconds` value.
- **Effort:** S. **Confidence:** high

### 9. A page snapshot rebuilds the hover-menu index and reads whole subtrees' text every time
`Sources/Fast/AgentPage.swift:506-519`, `Sources/Fast/AgentPage.swift:487`
- **What's wrong:** Each snapshot walks every stylesheet rule, keeps up to 300 `:hover` selectors and runs `querySelectorAll` for each. `refFor` reads `el.textContent` of every element that gets a ref and runs a regex over the whole string, then keeps only 120 characters. On a clickable card or row wrapper that means its whole subtree. `S.marks` is never pruned, unlike `S.refs`.
- **When it runs:** On every `snapshot`, and on the follow-up snapshot after every click, type and press (`Mcp.after`). It's slow on heavy pages (Gmail, big CSS).
- **Fix:** Cache `HOVER` per document and rebuild only when `document.styleSheets.length` changes. Take the label with a bounded text walk. Prune `S.marks` together with `S.refs`.
- **Effort:** S. **Confidence:** medium

### 10. The newest answer's whole Markdown is parsed again on every update
`Sources/Fast/ChatTranscript.swift:1247-1262`, `Sources/Fast/ChatTranscript.swift:1496`
- **What's wrong:** `ChatWords.body` runs `blocks()` (line split, regexes, table parsing) over the full message on every publication. During a WriteOut reveal it runs twice per 12 Hz tick, once for the hidden reserving layout and once for the visible text. `CodexVisualize.stripped(text)` runs two or three times per body (`words`, `onChange(of: words)`, init).
- **When it runs:** While an answer streams or is written out. It costs O(answer length) each tick, and long answers with tables or code cost the most.
- **Fix:** Memoize `blocks(text, streaming:)` the way `RichMemo` does. Compute `words` once per body, and parse only from the last closed block onward.
- **Effort:** M. **Confidence:** medium

### 11. Each click makes five socket round trips
`Sources/Fast/McpToolsPage.swift:361`, `Sources/Fast/Mcp.swift:974-1000`
- **What's wrong:** A click runs `agent-tabs` before, `act`, `settle`, `agent-tabs` again, then `snapshot`. Each step opens a new Unix socket connection, and `agent-tabs` serializes every agent tab just to diff ids.
- **When it runs:** Every agent click.
- **Fix:** Have `act` (or `settle`) return the ids of tabs the page opened, since the browser knows each tab's opener. That drops both `agent-tabs` calls.
- **Effort:** M. **Confidence:** medium

### 12. The chat field checks attached files on disk on every keystroke
`Sources/Fast/ChatComposer.swift:570-571`, `Sources/Fast/ChatComposer.swift:1605`, `Sources/Fast/ChatComposer.swift:781`
- **What's wrong:** `trouble` is computed in `body`, which `words` (@State) re-evaluates on each key. For each attached file it calls `fileExists`, `isReadableFile` and a size lookup. `long()` also measures the whole text with `NSString.size` on every key.
- **When it runs:** Every keystroke in the chat field that has files attached. It's small, but it is main-thread disk access on the typing path, and slow for iCloud or network files.
- **Fix:** Compute `trouble` when attachments change, not per key. Skip measuring in `long()` once the text is already long or contains a newline.
- **Effort:** S. **Confidence:** medium

### 13. Assistant MCP child processes are never stopped when idle
`Sources/Fast/AssistantRunner.swift:101-108`
- **What's wrong:** Up to 3 `yab mcp --assistant` processes per linked assistant are spawned on demand and kept until the assistant is unlinked or the process dies. Nothing reaps an idle one.
- **When it runs:** From an assistant's first busy moment until Yap quits. They hold memory while idle, but only if cloud assistants are linked.
- **Fix:** Terminate a child after a few idle minutes; `pick` already respawns as needed.
- **Effort:** S. **Confidence:** high

### 14. Gemini prepares its profile on the main thread on every start
`Sources/Fast/GeminiRunner.swift:648-735`, called from `Sources/Fast/GeminiRunner.swift:761`
- **What's wrong:** `prepare()` creates folders, prepares the keychain, enumerates `.agents`, then writes each config file and reads it back, all on the main thread before the process launches.
- **When it runs:** On every Gemini run. Only matters if Gemini is used.
- **Fix:** Run `prepare()` on a background queue, and skip writes when the file already holds the same bytes (it already compares settings).
- **Effort:** S. **Confidence:** medium

### 15. Reading the agent's output copies the rest of the buffer for every line
`Sources/Fast/Agents.swift:3284`
- **What's wrong:** `session.partial = Data(session.partial[after...])` copies the remaining bytes after each newline, which is quadratic in the number of lines per chunk.
- **When it runs:** On every stdout chunk from Claude Code or Codex. It's minor, but it runs on the main thread for every token burst.
- **Fix:** Track a read offset and compact once per chunk.
- **Effort:** S. **Confidence:** high

### 16. Settings › Memory reads every note again on app activation and every 2 s during Get to Know
`Sources/Fast/MemorySettings.swift:97-105`, `Sources/Fast/MemorySettings.swift:300-309`, `Sources/Fast/MemorySettings.swift:651-655`
- **What's wrong:** `reload()` reads every note in full on the main thread to build titles. Two `Timer.publish(every: 2)` keep ticking while the page is open, even when Get to Know isn't running; the closure then does nothing.
- **When it runs:** While Settings › Memory is visible.
- **Fix:** Reload only files whose modification date changed. Run the timer only while `knowingNow != nil`, or better, listen for the memory-write event.
- **Effort:** S. **Confidence:** high

## Bugs spotted

### Opening a finished task's chat moves it to the top of the list as if it were new
`Sources/Fast/Agents.swift:382` (`Session.read` didSet), `Sources/Fast/Agents.swift:774` (`reread`), `Sources/Fast/Agents.swift:691`, `Sources/Fast/Chat.swift:370` (`Chats.read`)
- **What's wrong:** `Chats.read` sets `session.read = true`. Its didSet calls `reread`, which keeps `chat(of:)` with `updated: Date()`. So just opening an unread task's answer resets its "last touched" time: it jumps to index 0, moves into "Today" and restarts its auto-archive clock. Picking a model on a chat does the same (`ChatColumn.swift:2231`).
- **When it runs:** Each time you open a finished task's chat while its session is still in memory.
- **Fix:** Carry over the old `updated` unless items, state or title changed. This is the same fix as finding 2.
- **Effort:** S. **Confidence:** medium

## Dead code and duplication

- `ChatAskCard` and `TabAskCard` (`Sources/Fast/AgentAskCorner.swift:733`, `:751`) are never used anywhere in Sources or Tests.
- Two update paths for the chat column: `ChatFeed` subscribes to `Agents`/`Chats` `objectWillChange` (`ChatColumn.swift:749`) and also polls at 10 Hz (`ChatColumn.swift:778`). Keep one (see finding 7).
- Each change builds `Agents.chat(of:)` twice: once in `changed()` for `Chats.keep`, again in `ChatFeed.look` (`Agents.swift:797`, `ChatColumn.swift:796`).
