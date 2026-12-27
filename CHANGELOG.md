# Changelog

# [v4.1.2]

- Stop repeated reading position prompts when KOReader and the server describe the same EPUB location differently.
- Resume sync automatically when the current, remote and paused EPUB positions match. Keep the review prompt if the positions differ or the queued upload changed during the check.

# [v4.1.1]

- Start the open-book position check sooner and show the comparison promptly after a response, while keeping the reader responsive and checking the active book before displaying it.

# [v4.1.0]

- Use the paired reader transport directly for metadata pulls. Require a book ID or hash before login or network access and keep the file ID for cursor scope.
- Remove unused API aliases, the inactive library-wide metadata scan and obsolete progress helpers. Preserve current-book pulls, queued edits, manual progress and auto pull on open.
- Apply shared credential and URL masking to console messages, file logs and saved diagnostics. Omit raw HTTP errors and book paths from transfer messages.
- Retry a paired failed receipt at most once per manual sync with a compatible Adapter. Preserve pending positions on lookup errors. Older acknowledgements cannot roll back a newer page turn, mark a changed note as delivered or advance its pull cursor.
- Acknowledge reviewed positions by exact device receipt. Retry outstanding acknowledgements after reconnecting.
- Invalidate cached routes across sleep and network changes. Record elapsed times for verified shelf downloads without logging the book URL.

- Retry missing notes and colors in paired create receipts, poll for confirmation after manual sync and handle JSON nulls when recording imported items in SQLite.

- Keep edited notes and bookmarks in sync, preserve EPUB anchors and single-page PDF highlight boxes, and avoid re-uploading imported items.
- Keep unconfirmed metadata after network failures. Run manual metadata uploads in the background where supported and distinguish queued receipts from confirmed delivery.

- Reduce the library and reader menus to four primary entries each. Group book-specific actions under This Book, including Send Current Progress. Keep the SimpleUI and gesture identifiers unchanged.
- Use one native settings hierarchy. Move shelf selection, preview, pending sync and the diagnostic connection test to Sync Center. Show Adapter conflicts separately from local pending counts. Remove duplicate settings, the unused folder picker and inactive placeholder buttons.
- Build the menu for the active reader or library instance, including books still being matched by hash. Group long-press actions in one GrimmLink dialog and support alternate file path fields.
- Close reading-status and completion dialogs when selecting or cancelling an action. Report busy shelf operations and failed setting writes.
- Queue the live reading position once for manual sending when offline queuing is enabled. Keep paused positions for review. Fix translation errors when showing HTTP 202 progress and metadata receipts.
- Add menu traversal, account switching, queue, file-dialog and cancellation regression tests.

# [v4.0.0]

For paired readers, upgrade to Adapter 1.0.2 before installing this release. Back up the plugin settings and database first.

### 4.0.0

- Add a monochrome GrimmLink Shelf Sync icon to the SimpleUI Quick Action picker. Select the existing Sync Shelf action to use it.

- Show immediate feedback for Sync Center actions and two stages for Sync All. Run manual queue requests through the Adapter worker, allow stopping between requests, and keep Android responsive while connecting.
- Show download speed and SHA-256 verification separately, keep resumed progress and UTF-8 titles intact, and process input during large file checks. Log first chunk timing and byte counts for Android downloads.
- Preserve the extension and book ID when shortening long UTF-8 filenames so Android can publish verified files.

- Verify the Adapter using a signed connect response. Race LAN and Tailscale IPv4 HTTP endpoints without inspecting the SSID. Accept optional alternate addresses only after confirmation.
- Compare a compact inventory before opening local mappings. Check per-device upload receipts. Preserve manual live verification for removal and conflict decisions.
- Resume interrupted transfers on the reader. Verify the entire file using SHA-256 and retain original editions. Offer explicit EPUB reading-data transfer with anchor checks and a mapping rollback.
- Add Library Repair, storage estimates, last verified route latency, edition review and battery-aware wake sync.

### 3.7.0

- Keep local position and metadata changes pending while the Adapter retries delivery. Distinguish queued items from confirmed uploads in Sync Center and review conflicts using live data.
- Retry after wake as the network returns.

### 3.6.0

- Read cached shelf catalogs, shelf deltas and Continue Reading from paired Adapters. Show cached data explicitly and require fresh data for cleanup.

### 3.5.0

- Pair with a one-time code. Check the Adapter in one request and show background Grimmory status separately. Support Auto, Local Only and Remote Only with a trusted alternate address. Keep KOSync Login available.

### 3.4.0

- Introduce six library actions and six reader actions. Move configuration and maintenance into grouped Settings. Review errors and retry failed downloads in Sync Center.
- Select multiple regular and read-only Magic Shelves. Merge shared books into one sequential queue with a mapping per shelf.
- Use Adapter 0.5 revisions for Delta Sync and offer Force Full Sync. Keep regular shelf compatibility with older Adapters.
- Keep local files by default. Pause cleanup when a Magic Shelf is unavailable. Require review and a fresh membership check for managed file deletion.

### 3.3.0

- Add Continue Reading in the main menu, Sync Center and KOReader dispatcher. Browse up to 20 current books from Adapter 0.4 and reopen previously verified local files offline.
- Check a missing book against the selected regular shelf. Adding it to Grimmory and applying Shelf Sync are separate choices. Guard against changed files, account switches and pending removals.

### 3.2.0

- Open Sync Center from GrimmLink or a KOReader gesture. Check pending work, paused progress, failed downloads and recent results locally.
- Preview regular shelf changes and download sizes before applying them. Verify membership again after confirmation. Downloads remain sequential.
- Review up to 25 local positions per book offline or load successful uploads from Adapter 0.3. Save the current position before restoring a selected entry.

### 3.1.0

- Pause conflicting progress uploads across restarts. Review the latest local and remote positions before resuming. Recheck the remote revision before a confirmed local write.
- Use Adapter 0.2 shelf snapshots when supported. Validate page boundaries, totals and book identities before planning. Recheck membership before local cleanup when there are removal candidates.
- Retry failed downloads from the completion dialog or Shelf Sync Settings using fresh membership and file details. Retrying a subset never triggers shelf cleanup.
- Detect Adapter features during Test Connection and Shelf Sync. Disable unavailable controls and keep legacy V2 paging available.

# [v3.0.10]

- Show a paginated list of Shelf Sync issues with affected book titles and actionable guidance, including HTTP 502 and errors with no available HTTP status.

# [v3.0.9]

- Make the GrimmLink Sync Shelf, Sync Pending, and Test Connection system actions dispatch correctly from SimpleUI Quick Actions and KOReader gestures.

# [v3.0.8]

- Retry the Local URL when Test Connection is pressed, even during Remote fallback cooldown, and return to Local after a successful test.

# [v3.0.7]

- Stream Android shelf downloads directly to the staging file and reject incomplete transfers when the server supplies a content length.

# [v3.0.6]

- Use one verified download request per shelf book with supporting Adapters; retain hash-based downloads with older Adapters.

# [v3.0.5]

- Reuse a newly issued Adapter session even when the following request fails. Android Local requests already in the queue share a sign-in attempt.
- Wait for connection tests and progress responses in a worker on Android Local HTTP, with a short main-process fallback if the HTTP request could not start.

- Keep Adapter login and progress responses in memory when handed back by the Android HTTP worker.
- Show when a manual progress pull is waiting, already in sync, or ready to retry after a timeout.

- Save recent Pull Progress and Shelf Sync request timings to `grimmlink-sync.log`.
- Renew a live Adapter session only when the Adapter reports that it is missing or invalid.

- Try the configured Remote URL in the same connection test when Local cannot be reached.

- Jump to the exact PDF page on Use Remote, including positions one page from the current page.

- Apply PDF progress after dismissing the dialog and verify the visible page before saving the local position.

# [v3.0.4]

- Use LuaSocket in the KOReader process for connection tests and remote progress pulls over direct IPv4 HTTP on Android, with shorter socket timeouts.
- Open the TCP connection in KOReader and hand it to the HTTP worker for Shelf Sync. Keep queued requests moving if the worker fails to start.
- Save the latest connection test to a shareable `grimmlink-connection.log` with request steps and timings. The log omits credentials, tokens, server URLs, and response bodies.
- Keep synced PDF series, series index, and language in Book Information and refresh SimpleUI Library after Shelf Sync.

# [v3.0.3]

- Restore R4 PDF Book Information lookup, including Android storage aliases and preference for shelf entries with series metadata.
- Refresh SimpleUI after shelf changes and apply synced metadata after cover extraction, including when manually resyncing existing books.
- Fetch progress in the background on open and from the reader menu. Share active pulls within a reading session and discard results after the book closes.
- Offer the remote position on manual pull when it differs and the local position is newer.

# [v3.0.2]

- Show synced series, series index, and language in PDF Book Information, including books already downloaded when their shelf is synced again.

# [v3.0.1]

- Reuse the authenticated Adapter session on repeated connection tests. Report whether the session check or sign-in timed out and whether the Adapter health endpoint was reachable.
- Add per-request and Adapter health response timings to connection diagnostics for investigating device-specific network delays.
- Probe direct TCP connectivity to the Adapter and report whether KOReader's HTTP proxy is enabled when both authenticated HTTP and health checks time out.
- Run Test Connection and regular shelf reads in the background. Allow more time for Adapter authentication and show the Adapter's error in the connection result.
- Load every page of a regular shelf and abort sync when a page fails or the page boundary changes. Handle optional shelf metadata returned as JSON null.
- Download shelf books on Android using KOReader's built-in HTTP client in a background process, so a slow transfer or missing shell tools leaves the interface responsive.

# [v3.0.0]

### Upgrade from v2.x
- Set Server URL in the KOReader plugin to the GrimmLink Adapter V2 base URL and sign in with your KOSync username and password.

### Fixes
- Convert pulled EPUB bookmark CFIs to KOReader XPointers and add bookmarks to the live reader list; a failed conversion stays retryable instead of being placed at a guessed location.
- Preserve Adapter bookmark identities when re-queueing edits, and avoid sending a duplicate create after pulling remote PDF bookmarks.
- Read Adapter batch results correctly, preserve PDF format in queued metadata, and keep failed or disabled pull items available for retry.
- Preserve Adapter pagination cursors and send the latest queued rating without replaying older scores.
- Apply remote bookmark and annotation deletions by matching identity, and clear local ratings on remote reset.
- Retry starting the reading session when the document is not ready yet, allow cold authentication time for progress pulls, and show the progress prompt before resolving book metadata.
- Defer remote book resolution until after the KOReader reader has had time to finish its initial document render.
- Defer manual progress pulls until after the reader menu closes, and skip the jump-choice dialog when both devices are already at the same position.
- Defer automatic and manual V2 progress pulls until the reader UI is settled, using KOReader's built-in HTTP client so Android does not depend on external shell tools.
- Avoid shadowing KOReader's gettext function in progress-sync error handling, which could raise a Lua exception when a V2 progress request failed.
- Launch V2 background progress pulls without a fragile shell preflight, and let the request script select Android's absolute BusyBox path or report the real process error.
- Allocate background-request files inside KOReader's writable cache because Android's Lua runtime may not implement `os.tmpname()`.
- Increased the connection-test authentication timeout so first-use Adapter account linking can finish its Grimmory verification round trips without a false network timeout.
- Ignore LuaJIT `function: 0x...` values when choosing a shelf-download hash, and resolve the verified current hash from Adapter by book ID instead.

### Adapter V2 migration
- Switched KOReader requests to Adapter V2 sessions, bearer authentication, verified book resolution, native progress payloads, regular shelves, and hash-checked downloads.
- Clarified that the password field takes the plain KOSync password and always hashes it locally, including when the password looks like a 32-character hex string.
- Use the Adapter V2 primary-file hash lookup for shelf downloads and the read-status routes for completion actions.
- Kept the native XPointer/page position in offline retries and reject a success response when V2 did not actually sync the KOReader position.
- Marked Magic Shelf sync unsupported until Adapter V2 exposes it.

### Tests
- Covered V2 session authentication, progress conversion, skipped native writes, and the small-percentage PDF case; ran the complete KOReader test suite.

# [v2.0.0]

### Improvements
- Cut normal GrimmLink sync traffic over to the backend v1 API island at `/api/grimmlink/v1`, including auth, progress, sessions, metadata, shelves, downloads, and read status.
- Moved metadata queue flushes to the GrimmLink v1 push-pull batch endpoint while preserving existing per-item queue result handling.
- Made manual remote metadata pulls resolve the open/current book instead of sweeping cached books, using the existing `GET /api/grimmlink/v1/syncs/metadata` endpoint.
- Moved manual metadata pulls to a background curl/wget request with staged progress, duplicate-run protection, and guarded request/apply errors so slow networks do not block or crash the KOReader UI.
- Added `Pull Remote Metadata Now` to the top-level GrimmLink Reader menu while a book is open.
- Added a guarded KOReader HTTP compatibility fallback whenever a manual background metadata pull cannot start, with an explicit wait message before the potentially blocking request.
- Removed the PDF Web Reader bridge and now use native GrimmLink progress as the single sync path for every supported format, including PDFs.
- Simplified native progress queueing and conflict dialogs after removing the bridge, and discard unsupported legacy progress queue rows during database repair.
- Prevented duplicate remote-jump prompts by replacing any stale conflict dialog before showing another.
- Scoped metadata cursors per server, user, book, and metadata type, and only advance them after a successful pull/apply pass.
- Added clear metadata pull outcomes for missing book context, authentication, connectivity, missing/forbidden books, malformed responses, empty results, and applied/skipped counts.

### Tests
- Updated API client coverage to assert the centralized GrimmLink v1 API prefix and migrated endpoint paths.
- Added API client coverage for metadata push-pull batch response normalization.
- Added current-book resolver, cursor isolation, metadata application, duplicate prevention, partial failure, background progress, compatibility fallback, and pull error coverage.

# [v1.5.1]

### Fixes
- Fixed Kindle/legacy-database shelf sync failures where `pending_shelf_removals` could still be on the pre-`shelf_type` schema and crash with `no such column: shelf_type`.
- Made schema repair fail fast when shelf sync table migrations do not complete, instead of silently continuing with an incompatible database schema.
- Made pending queue replay resilient to single-step crashes so one broken queue no longer blocks the rest of the pending sync pass.
- Added async shelf-download fallback to blocking downloads when curl/wget startup or monitoring fails on-device.
- Fixed shelf-sync snapshot fast-path so stale local shelf mappings still run cleanup instead of being skipped when the snapshot token is unchanged.
- Fixed two-way regular-shelf deletions when `download_dir` is blank by resolving the auto-managed `/Book` directory before applying local delete safety checks.
- Fixed stale orphan shelf mappings from previously selected shelves so they no longer block local cleanup for the currently selected Regular/Magic shelves.

### Improvements
- Added short follow-up pending-sync rounds after resume/network reconnect so large offline backlogs can drain in smaller slices on e-readers.
- Increased pending shelf-removal drain throughput during shelf sync so large shelves clear queued removals faster on low-power devices.

### Tests
- Added coverage for pending-sync step isolation and summary reporting.
- Added helper-spec coverage for batched pending-sync follow-ups and async-download fallback to blocking shelf downloads.

# [v1.5.0]

### Improvements
- Ignored `.agents/` in `.gitignore` so local agent workflow files stay out of normal git status and release commits.

# [v1.4.11]

### Improvements
- Updated `generate-version.sh` so release sync no longer regenerates the deprecated `_meta.lua.name` field.

# [v1.4.10]

### Improvements
- Extracted progress snapshot, push/pull, pending-progress replay, and PDF bridge helpers into `grimmlink_progress_controller.lua`.
- Extracted reading session lifecycle and pending-session replay helpers into `grimmlink_session_controller.lua`.
- Extracted updater, queue cleanup, database status, and maintenance menu actions into `grimmlink_maintenance_controller.lua`.
- Extracted runtime shell, tracking/context helpers, and pending-sync orchestration so `main.lua` now acts as a composition root.
- Added a whitelist-based device debug command hook so GrimmLink functions can be exercised from ADB via command/result files.
- Removed the deprecated `_meta.lua.name` field so KOReader no longer warns about GrimmLink plugin metadata during startup.

### Tests
- Confirmed progress payload, conflict/apply, offline queue, and PDF bridge coverage after controller extraction.
- Confirmed session open/close, pending-session replay, and lifecycle callback coverage after controller extraction.
- Confirmed updater flow, queue cleanup prompts, quick cleanup, and startup update-check coverage after maintenance extraction.
- Re-ran helper specs and full plugin suite after the final main.lua cleanup.
- Added coverage for device debug command execution, result-file processing, and lifecycle-triggered command checks.

# [v1.4.9]

### Improvements
- Extracted lifecycle and dispatcher wiring into `grimmlink_lifecycle_controller.lua` without changing sync core behavior.
- Extracted shelf sync orchestration, progress UI, shelf cache, and shelf picker helpers into `grimmlink_shelf_controller.lua`.

### Tests
- Added lifecycle callback coverage for reader ready, close/suspend, end-of-book prompts, resume sync scheduling, teardown, and dispatcher actions.
- Confirmed shelf sync orchestration remains covered by focused helper and shelf sync specs after controller extraction.

# [v1.4.8]

### Features
- Added `Reading Completion` to the reader top-level GrimmLink menu for current-book finish actions in one place.
- Added a reading completion action flow with `Finish & Sync Now`, `Mark as Read`, `Set Rating`, and `Cancel`.
- Added an automatic close-book Reading Completion prompt for books finished at `99%+`.
- Added a KOReader end-of-book Reading Completion prompt that waits for KOReader's own end-of-document dialog to close first.
- Added a `First Run Setup Wizard` for core connection, credentials, device name, and recommended e-reader mode onboarding.
- Added GrimmLink settings backup/restore actions with a portable JSON backup file stored under `KOReader/settings/Grimmlink-setting-backup`.
- Added `Historical Import` from KOReader `statistics.sqlite3`, grouped into GrimmLink pending reading sessions.
- Added `Local Diagnostics Bundle` export with a redacted JSON snapshot for support/debug workflows.

### Improvements
- Reused backend-supported `READ` status actions inside the completion flow when available.
- Reused the same Reading Completion actions for the in-book menu, the KOReader end-of-book prompt, and the delayed close-book fallback prompt.
- Made the Reading Completion prompt Kindle-friendly by waiting on KOReader's `end_document` widget instead of relying only on a timing delay, while keeping local once-per-completion-cycle dedupe.
- Upgraded Reading Completion `Set Rating` to a WorldTeacher-style `1-10` score while still mirroring KOReader's local `1-5` stars for device-native display consistency.
- Auto-marked older already-configured installs as setup-complete so the first-run prompt only targets genuinely unconfigured devices.
- Added local historical-import dedupe tracking so rerunning the same KOReader history import does not requeue the same sessions repeatedly.
- Refactored major GrimmLink flows into focused controller/helper modules while preserving the existing KOReader lifecycle entrypoints.

### Fixes
- Updated metadata rating dedupe keys so changing a rating can queue a fresh metadata sync instead of being skipped as already-synced history.
- Prevented delayed Reading Completion prompts from reusing the live DocSettings object for the wrong book if another document opens immediately after close.
- Preserved exact odd completion ratings like `7/10` in metadata sync payloads instead of collapsing them to KOReader-only `1-5` star values.

### Tests
- Added Reading Completion menu coverage and current-book rating persistence tests.
- Added close-book Reading Completion prompt coverage, prompt dedupe coverage, and reread reset coverage.
- Added KOReader end-of-book prompt coverage and end-dialog wait coverage.
- Added exact `1-10` rating extraction, payload, and dedupe coverage.
- Added helper/menu coverage for first-run setup prompting, setup wizard save flow, and settings backup payload restore.
- Added diagnostics bundle path/redaction coverage, historical page-stat grouping coverage, and historical import dedupe coverage.
- Added database coverage for historical import dedupe storage helpers.
- Added helper coverage for the extracted controllers and menu builder paths.

# [v1.4.7]

### Features
- Added `E-reader Friendly Mode` under `Advanced Setting > Tracking & Network` as a conservative network preset for e-reader sleep/resume workflows.

### Improvements
- Added network mode status to debug export and Tracking & Network menu.

### Tests
- Added menu and preset coverage for E-reader Friendly Mode.
- Confirmed focused helper specs and full Lua spec suite pass locally.

# [v1.4.6]

### Features
- Added configurable Device Identity settings under `Advanced Setting > Device Identity`.
- Added editable `device_name` and `device_id` values for progress, session, and metadata sync payloads.

### Improvements
- Normalized configured device identity text by trimming extra whitespace and collapsing repeated spaces.
- Updated debug export to show the configured device name instead of only the default KOReader model.
- Documented `device_name` and `device_id` in README settings.

### Tests
- Added menu and save-flow coverage for Device Identity settings.
- Confirmed focused helper specs and full Lua spec suite pass locally.

# [v1.4.5]

### Fixes
- Fixed `normalizePercent` NaN handling in `grimmlink_util.lua` so CI/runtime behavior is consistent under Lua 5.1 (`tonumber("NaN")` now returns `nil` outcome in normalization flow).
- Confirmed plugin test suite and CI guard checks pass after the fix.

# [v1.4.4]

### Features
- Added queue/action modularization:
  - `grimmlink_pending_sync.lua`
  - `grimmlink_progress_sync.lua`
  - `grimmlink_matching.lua`
  - `grimmlink_deletion.lua`
  - `grimmlink_menu_actions.lua`
  - `grimmlink_util.lua`
- Added context-aware GrimmLink top-level menu behavior while reading:
  - focused reading-mode actions (`Pull Remote Progress`, `Manual Reading Status`, `Sync Summary`)
  - reduced top-level clutter in reader context.

### Improvements
- Refactored large menu construction paths to reduce duplication and improve maintainability.
- Moved Maintenance menu builder and status/reader menu helpers into `grimmlink_menu_actions.lua`.
- Standardized utility delegation and queue counter helpers to simplify core flow code.

### Fixes
- Hardened menu action/test environment compatibility (`ffi/util` fallback in menu-actions module tests).
- Added and expanded tests for extracted modules and menu behavior.
- Preserved CI guard compatibility for updater repo, endpoint policy, naming policy, and logging safety checks.

# [v1.4.3]

### Features
- Connection setup now includes both Local URL and Remote URL in one flow, with optional nickname fields inline (`Home URL Nickname`, `Remote URL Nickname`).
- Added friendly target labeling in connection tests: `Active server` now prefers configured nickname, then falls back to `Local`/`Remote`.
- Added split test modes:
  - `Test Connection`: concise output
  - `Test Connection with Diagnostics`: extended route/failure details
- Added richer debug export for connection routing and recent test outcomes.

### Fixes
- Reworked URL routing to local-first policy without requiring SSID detection; temporary remote fallback is driven by recent local transport failures/cooldown.
- Fixed fallback stickiness by keeping primary URL stable and preventing unintended permanent server URL switching.
- Prevented `Test Connection` from double-wait behavior by disabling fallback retry during the test attempt.
- Reduced perceived UI freeze during connection tests:
  - shorter auth test timeouts
  - immediate `Testing connection...` popup with explicit duration output
- Reduced wake/resume lag by deferring resume-time network work and adding a post-resume grace window to avoid duplicate immediate network-trigger sync.
- Updated connection menu structure to reduce extra items by moving nickname input into Local/Remote URL edit flows.

# [v1.4.0]

### Features
- Added Shelf Sync v2 schema + migration (`shelf_type`) for multi-shelf-safe tracking in `shelf_sync_map`, `pending_shelf_removals`, and `shelf_sync_tombstones`
- Added Magic Shelf API support in GrimmLink (`/api/koreader/shelves/{shelfType}/{shelfId}/books`) with regular-endpoint fallback
- Added regular/magic shelf picker groups and typed shelf labels (`[Regular]`, `[Magic]`)
- Added optional separate Magic Shelf download directory settings
- Added multi-shelf local-delete safety: keep local file when the book is still tracked by another synced shelf
- Added rule-based magic shelf remove handling support path (backend may return unsupported; no server/library file deletion)
- Added local metadata extractor foundation for KOReader DocSettings (rating, highlights/notes, bookmarks)
- Added local pending metadata queue with stable dedupe keys and synced-history tracking
- Added metadata batch upload worker (`syncPendingMetadata`) targeting Grimmory `POST /api/koreader/syncs/metadata`
- Added Metadata Sync settings: enable switch plus per-type toggles for rating, highlights/notes, and bookmarks
- Added metadata retry/drop policy: retry failed items with max retry cap, drop invalid items with safe logging
- Added `Preview Metadata` menu action showing rating/count diagnostics and pending metadata total
- Added file logger rotation/cleanup with sensitive-value redaction and new `Clear Logs` maintenance action
- Added `Export GrimmLink Debug Info` with redacted connection/auth fields and queue diagnostics
- Added per-book tracking state (default enabled) and tracking-aware sync guards for open/close/session/metadata flows
- Added guarded FileManager long-press integration for per-book actions when hold-menu APIs are available
- Added conservative network QoL settings for manual/offline sync confirmation and resume-triggered pending sync cooldown
- Added Maintenance/Data Management actions for local queues/history/tombstones with confirmation prompts and DB status counters
- Added current-book maintenance helpers: rebuild metadata queue, force metadata resync, and re-match current book
- Added manual KOReader read-status UI with backend capability detection and status labels (Reading/Read/Unread/On Hold/Abandoned/Re-reading)
- Added explicit shelf ID validation/save flow with selectable shelf type (`regular`/`magic`) using KOReader shelf APIs
- Added per-book disk-space checks before shelf downloads with safe skip-and-continue behavior when storage is insufficient
- Added KOReader backend endpoints for supported manual statuses and manual status updates
- Added CI guards for forbidden legacy endpoints, legacy naming drift, risky secret logging, and plugin structure validation

### Notes
- Metadata sync is upload-only in this phase (KOReader/GrimmLink -> Grimmory)
- No metadata pull-to-KOReader behavior yet
- No deletion sync behavior in this phase
- Shelf sync local cleanup only applies to GrimmLink-managed local files; server/library files are never deleted
- Simultaneous regular+magic auto-run is currently partial: when both are enabled, regular shelf runs first
- If free-space checks are unavailable on a device build, shelf download proceeds with a safe warning (no crash/no forced block)

# [v1.3.3]

### Features
- Settings Tab: inject a dedicated GrimmLink tab into the KOReader menu bar (toggleable via Settings → Settings Tab; takes effect after restart)
- Reader menu: new "Pull Remote Progress" item opens the local/remote conflict dialog for the current book
- Update install: replaced silent toast with a ConfirmBox offering "Restart Now" or "Later"

# [v1.3.2]

### Fixes
- Kindle compatibility: lfs fallback `attributes()` now checks `test -d` before `io.open()` — on Linux `io.open()` succeeds on directories causing shelf sync to resolve the wrong download path
- Kindle compatibility: shelf sync now downloads books to `/mnt/us/documents/Book/` so Kindle's native library indexes them automatically

# [v1.3.1]

### Fixes
- Kindle compatibility: make `lfs` (LuaFileSystem) optional so the plugin loads on Kindle KOReader builds where the module is unavailable — previously caused "GrimmLink is still starting up" on every action

# [v1.2.0]

### Features
- Series metadata support for SimpleUI browsing — books with series info are now organized in SimpleUI's "Browse by Series"
- Redesigned menu structure with grouped settings and `keep_menu_open` on toggles
- Redesigned shelf sync completion dialog with aligned labels and bullet points

### Fixes
- Database migration crash when adding series columns (ljsqlite3 PRAGMA compatibility)
- Lazy-load SQ3 and json modules to avoid startup crashes on missing dependencies
- Fixed bookinfo_cache path and directory trailing-slash matching
- Wrapped db:init() in pcall to prevent cascading init failures
- Fixed Unicode em-dash mojibake on KOReader e-ink display
- Resolved empty download_dir causing metadata index to not be created

# [v1.1.0]

### Features
- Shelf sync with automatic book downloading
- Two-way delete sync
- Fast sync with configurable cache duration
- PDF web reader bridge for progress sync
- Auto-update from GitHub releases

# [v1.0.0]

- Initial release — reading progress and session sync with Grimmory server
