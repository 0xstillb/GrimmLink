<h1 align="center">📚 GrimmLink</h1>

<h3 align="center">✨ KOReader companion for GrimmLink Adapter V2</h3>

<p align="center">
  <strong>🔄 Sync reading progress, ⏱️ sessions, 🗂️ regular shelves, 📝 metadata, and 📥 downloaded books through <a href="https://github.com/0xstillb/grimmlink-adapter">GrimmLink Adapter V2</a>.</strong>
</p>

<p align="center">
  <img alt="Version" src="https://img.shields.io/badge/version-v4.1.1-111111?style=for-the-badge" />
  <img alt="KOReader" src="https://img.shields.io/badge/KOReader-plugin-3A3A3A?style=for-the-badge" />
  <img alt="GrimmLink Adapter V2" src="https://img.shields.io/badge/Adapter-V2-6B46C1?style=for-the-badge" />
  <img alt="Status" src="https://img.shields.io/badge/status-active%20development-0E9F6E?style=for-the-badge" />
</p>

<p align="center">
  <a href="#features">✨ Features</a> ·
  <a href="#installation">🚀 Installation</a> ·
  <a href="#configuration">⚙️ Configuration</a> ·
  <a href="#how-it-works">🔄 How It Works</a> ·
  <a href="#development">🛠️ Development</a> ·
  <a href="#roadmap">🧭 Roadmap</a>
</p>

<p align="center">
  <strong>📍 Progress Sync</strong> ·
  <strong>🗂️ Multi-Shelf Sync</strong> ·
  <strong>📦 Offline Queue</strong> ·
  <strong>🧰 Diagnostics</strong>
</p>

---

> ✅ **GitHub-ready:** this README intentionally uses Unicode emoji in headings, navigation, feature cards, notes, and flow sections for a more polished project landing page.

## 👋 What is GrimmLink?

**GrimmLink** is a KOReader plugin that connects to [GrimmLink Adapter V2](https://github.com/0xstillb/grimmlink-adapter), which works with the official upstream [Grimmory project](https://github.com/grimmory-tools/grimmory). The plugin does not require the former `0xstillb/grimmory` fork or its custom GrimmLink API endpoints.

The Adapter is the bridge between KOReader and Grimmory: it authenticates the linked KOSync account, translates the plugin's Adapter V2 requests to Grimmory's supported APIs, and returns the data in the format the plugin expects. Configure GrimmLink with the Adapter URL; configure the Adapter with your Grimmory server and linked KOSync account.

```text
KOReader + GrimmLink  ⇄  GrimmLink Adapter V2  ⇄  Official Grimmory upstream
```

Reading progress, sessions, supported shelves, downloaded books, and selected metadata can then move between your e-reader and Grimmory.

Open a book in KOReader. Read offline. Close the book. Reconnect later. GrimmLink quietly handles the sync work in the background.

> 💡 GrimmLink is designed for real e-reader usage: unstable Wi-Fi, long reading sessions, large libraries, local servers, remote servers, and devices that are not always online.

---

## 🎯 Why GrimmLink?

Most reading sync tools solve only one part of the problem: progress.

GrimmLink aims to become the full KOReader companion layer for Grimmory:

- 📍 **Progress sync** for KOReader-native reading positions
- ⏱️ **Reading session sync** for reading history and stats
- 🗂️ **Shelf sync** for selected Grimmory shelves
- 🪄 **Read-only Magic Shelves** with Adapter 0.5 and a compatible Grimmory account
- 📦 **Offline queue** for unreliable network conditions
- 📥 **Local book downloads** through the Adapter's verified hash route
- 📝 **Metadata sync** for ratings, annotations, and bookmarks
- 🧰 **Diagnostics and backup tools** for real-world debugging

---

<a id="features"></a>

## ✨ Features

### Adapter 1.0.2 and Plugin 4.0.0

Upgrade the Adapter first. Back up the SQLite database, encryption key and KOReader settings before upgrading. Keep your previous plugin folder outside KOReader's plugins directory. Extract the new ZIP into plugins and restart KOReader. The previous KOSync login remains available. Paired mode in 4.0 needs Adapter 1.0 and KOReader with ffi/sha2 and a system random source.

- **Auto** uses signed probes without SSID or location access. It races two numeric HTTP IPv4 addresses. Hostnames and HTTPS use ordered checks. Set `READER_LAN_URL` and `READER_TAILSCALE_URL` on the Adapter to offer both at pairing, or set **Remote URL** manually. Only approve two addresses of the same trusted server. A signed probe authenticates the response. It does not encrypt subsequent HTTP traffic. Use a trusted private network or HTTPS.
- **Sync Shelves** compares the previous successful inventory with the Adapter index. It can skip a full local scan for up to one day when the server snapshot is at most three minutes old. Use **Force Full Sync** for a live recheck. Auto shelf sync on wake defers bulk downloads at or below 15% battery when the reader reports that it is unplugged.
- **Retry Failed Downloads** can resume an interrupted transfer from the saved prefix. The Adapter rereads the upstream file and sends the remaining bytes. On Android with a paired Adapter, progress includes saved bytes and the average MiB/s counts only the current transfer. The reader shows a separate SHA-256 verification step before accepting the file. Leave room for a second temporary copy. Downloads remain sequential.
- For long original filenames, Shelf Sync shortens the stem at a UTF-8 boundary and includes the book ID and extension within 200 bytes so Android can rename the temporary files.
- **Settings → Shelf Sync → Library Repair & Storage** checks selected shelves, reports usage and missing or altered files and lists identical copies by count. A repair downloads a new copy after confirmation. Previously downloaded files without a saved checksum have limited verification.
- **Settings → Shelf Sync → Book Updates** keeps the original file. Detection uses the primary file ID, size and optional upstream hash or modification field. An in-place replacement of identical size can be missed if no revision is available. For managed EPUBs, close both books and use **Copy reading data** before opening the new copy. Copying requires a matching position, text and CFI for all saved anchors and no destination sidecar. **Restore original** switches the mapping back and keeps both files.
- **Devices** shows the last reported inventory and queue counts per reader. **Sync Pending** polls upload receipts for confirmed delivery. The last connection result is a snapshot.

#### Pairing

1. Sign in to the Adapter at `/api/grimmlink/v2/local/metadata` and connect the background account once. Open **Devices** and generate a six-digit pairing code. If the browser signed in automatically, confirm the account before pairing or revoking a device.
2. In KOReader open **GrimmLink → Settings → Connection → Pair Device**. Enter the trusted Adapter address and code within five minutes. A bare IPv4 address uses HTTP port 8085. Prefer HTTPS. Only use HTTP on a trusted private LAN or Tailscale connection.
3. Check **Sync Center → My Shelves** after switching accounts. Use **Sync Center → Test Connection** to see the Adapter response and the last background Grimmory check independently. In **Auto** mode, only approve a Remote URL belonging to the same Adapter.

A paired reader can reach the Adapter even during a Grimmory outage. Shelf and Continue Reading caches show their age. Use **Force Full Sync** to fetch a fresh shelf. Book files still download one at a time. Cleanup and manual conflict decisions require live data.

The Adapter retries queued positions, ratings, bookmarks and annotations in the background. **Sync Pending** checks for confirmation and resends locally retained changes. A queued change is still waiting for Grimmory. Keep the reader settings private. Revoking a reader in **Devices** cancels its pending Adapter uploads. Pairing uses the official book progress API and requires the EPUB converter for XPointer positions. Keep **KOSync Login** if you rely on native KOSync mirroring.

### Library and reader menus

| Where | Main actions |
|---|---|
| Library | **Sync Shelves**, **Continue Reading**, **Sync Center**, **Settings** |
| Open book | **Sync Reading Progress**, **This Book**, **Sync Center**, **Settings** |

The first library action is **Connect to GrimmLink** until you configure an account. When Shelf Sync is off or no shelf is selected, it opens **My Shelves**. To send data without checking shelves, use **Sync Center → Sync Pending**. **Test Connection** includes diagnostics. The five existing gesture and SimpleUI actions retain their identifiers.

**Sync Reading Progress** checks the remote position and lets you review differences. **This Book → Send Current Progress** saves the current position and runs the pending queue when offline queuing is enabled. A paused conflict opens review first. **This Book** also contains progress history, completion, reading status, notes, bookmarks and re-matching. In the library, long-press a file and choose **GrimmLink…** for tracking, matching or debugging. Some History views have their own menu. Use Library if this option is absent.

**Settings** groups Connection, Shelf Sync, Progress & Tracking, Backup & Updates, and Advanced. Under **Progress & Tracking**, you can change automatic checks on open and sends on close, configure metadata types, and set network behavior. Under **Advanced**, you can enable the plugin, change tab visibility, inspect diagnostics and run maintenance. Paired readers can switch accounts or revoke access under **Connection → Change or Revoke Device**.

Select multiple regular and Magic Shelves in **Sync Center → My Shelves**. Tap **Count** to check the unique total without changing your saved selection. Saving a nonempty selection enables Shelf Sync without starting downloads. The first regular shelf is the target when you explicitly add a book. A Magic Shelf is read-only. If unavailable, it stays selected and cleanup pauses. Shared titles download once, one book at a time. A changed primary file gets a new destination so the old copy remains intact.

After the first successful sync, Adapter 0.5 can send only changes. **Settings → Shelf Sync → Force Full Sync** bypasses the stored revision. A full list still reuses tracked files. **Sync Center → View Issues** shows the last shelf errors.

Local copies are kept by default. With two-way deletion enabled, an explicit review and fresh membership check precede file removal. Only a managed copy with a matching recorded file stamp and no remaining references qualifies. Automatic sync and retries skip destructive actions. A queued server removal requires confirmation and another sync to reconcile local files. Deleting sidecars is a separate opt-in.

### Continue Reading (3.3 and later)

Open **GrimmLink → Continue Reading** in the library or **Sync Center → Continue Reading** inside a book, or assign **GrimmLink Continue Reading** to a gesture or SimpleUI button. Adapter 0.4 reads the 20 most recent eligible books from Grimmory. Five titles appear per page. The last successful list is saved per account and server settings.

Select a title to verify the current primary file against local copies. First verification requires the Adapter's read-only hash lookup. **Open Book** uses KOReader's regular open flow, including your auto-pull setting and conflict review. For the current book, choose **Sync Reading Progress**. When offline, the plugin can open previously verified files that still match the saved hash.

For a missing book, choose **Check Shelf Sync**. If necessary, confirm **Add to Shelf** to add the title to the selected regular shelf on Grimmory. This takes effect immediately. The subsequent preview covers all selected shelves. Cancelling this preview keeps the server addition. **Verify and Sync** checks the plan again before starting the normal sequential sync. Browsing the reading list never starts a download.

### Sync Center (3.2 and later)

Open **GrimmLink → Sync Center** or assign **GrimmLink Sync Center** to a gesture. Opening the center reads local counters and the last queue and shelf results. The route reflects the last connection check. **Refresh** reloads local counters. **Test Connection** requests fresh Adapter status. The local queue and Adapter conflicts are separate. An HTTP 202 receipt means the Adapter accepted a request and Grimmory confirmation is pending. **Sync All** first checks pending positions, sessions and metadata, then checks the selected shelves. The dialog shows the current step and ignores repeat taps. **Stop sync** during the queue stage stops after the current request. Pending items stay on the device until confirmed. Paused conflicts still need manual review.

Use **Preview Changes** for the selected shelves. **View changes** lists planned downloads, estimated size, mapping updates, possible local removals and queued shelf removals. **Cancel** leaves files, mappings and the removal queue alone. **Verify and Sync** reads the shelf again and requests another review if the plan has changed. Downloads run one at a time.

With a tracked book open, choose **This Book → Progress History**. Up to 25 recent local positions per book are available offline. **Load Adapter History** requests successful uploads recorded since Adapter 0.3. EPUB restoration needs a KOReader XPointer. Select a position and confirm **Restore**. The plugin saves your current place first and jumps locally. Auto-push on close still applies. A paused upload remains paused until reviewed.

Adapter 0.3 also shows recent progress upload results at `/api/grimmlink/v2/local/metadata#devices`. The timestamps reflect requests received by the Adapter. They do not indicate current connectivity.

### 📍 Reading Progress Sync

When **Check Progress on Open** is enabled, the plugin starts the remote position check shortly after the reader is ready and displays the comparison as soon as the response is processed. Network and document loading can affect the time. The manual action remains available under **Sync Reading Progress**.

With an Adapter advertising `readerRecoveryV1`, manual sync can retry a failed receipt after the underlying issue is fixed. Background polling never retries a terminal failure by itself. A newer upload for the same book and type prevents a stale retry. A reviewed position is acknowledged on the next progress sync for that pairing. Older conflicts without a receipt require separate review.

If you turn a page or edit a note while waiting for an acknowledgement, the newer revision stays queued for the next sync. The earlier response does not mark that revision as sent.

Verified downloads remain sequential. With debug logging enabled, look for `GrimmLink verified download` to compare lookup, route selection, transfer including incoming file writes, verification and copy, and final rename times in milliseconds. Transfer times depend on Wi-Fi and storage. The checksum is still required before publication.

A conflicting upload is paused in SQLite. Other books continue syncing. For EPUBs, GrimmLink asks KOReader to compare differently written XPointers in the open document. When a pull confirms that the current, remote and paused positions all match, sync resumes without a jump or another upload. A matching page number alone is insufficient.

Open the book and choose **Sync Reading Progress** to review unresolved differences. **Keep Local** asks for confirmation before sending. **Use Remote** clears the pause after a successful jump. **Decide Later** keeps the pause across closing, reconnecting and restarting. If the remote position was removed, a manual pull lets you discard the paused upload and resume future syncs. Clearing ordinary pending uploads preserves paused items.

Adapter 0.2 rechecks both positions using a revision before accepting a reviewed write. On older V2 servers the plugin re-reads the remote position first. This fallback cannot prevent a simultaneous write after the check.

GrimmLink can push and pull reading progress between KOReader and Grimmory.

| Capability | Status |
|---|---:|
| Pull progress when opening a book | ✅ |
| Push progress when closing a book | ✅ |
| Manual push / pull | ✅ |
| Conflict handling | ✅ |
| Fixed-page format support | ✅ |
| Reflowable format support | ✅ |
| Offline progress queue | ✅ |

Supported fixed-page formats include:

```text
PDF, CBZ, CBR, CB7, DJVU
```

Supported reflowable formats include:

```text
EPUB, MOBI, AZW, AZW3, FB2, HTML, TXT, DOCX
```

---

### ⏱️ Reading Sessions

GrimmLink tracks reading activity and sends reading sessions to Grimmory.

It supports:

- 🟢 session start / end tracking
- ⏳ duration calculation
- 📊 start and end progress
- 🧮 minimum session duration threshold
- 📦 batch upload for pending sessions
- 🕰️ historical import from KOReader statistics data

This allows Grimmory to understand not only **where** you are in a book, but also **how** you read.

---

### 🗂️ Shelf Sync

#### SimpleUI Quick Action

Restart KOReader after installing GrimmLink. In SimpleUI, add or edit a Quick Action, select **Plugin → GrimmLink: Sync Shelf**, then choose **GrimmLink Shelf Sync** in the icon picker and save. For the system action picker use **GrimmLink Sync Shelf**. Both use the same selected shelves.

GrimmLink copies [the shelf icon](grimmlink.koplugin/icons/GrimmLink_Shelf_Sync.svg) to `settings/simpleui/sui_icons/` when it detects SimpleUI. Existing icons and shortcuts are preserved. If the icon is missing, choose **Browse…** and select `plugins/grimmlink.koplugin/icons/GrimmLink_Shelf_Sync.svg`.

Bring selected Grimmory shelves into KOReader.

Adapter V2 supports regular shelves and adds read-only Magic Shelves in 0.5. In 3.1, **Test Connection** and **Shelf Sync** detect available features for the active route and account. Magic Shelf controls are disabled when the Adapter reports them unavailable. **Sync Center → Test Connection** runs the diagnostic check for the current login mode.

| Shelf Feature | Status |
|---|---:|
| Regular shelf sync | ✅ |
| Magic shelf sync | Read-only with Adapter 0.5 when available |
| Regular + Magic sync | Not available in Adapter V2 |
| Download books from Grimmory | ✅ |
| Reuse existing downloaded files | ✅ |
| Fast sync cache | ✅ |
| Cancel long sync jobs | ✅ |
| Free-space safety checks | ✅ |
| Local cleanup for removed shelf books | ✅ |
| Async → blocking download fallback | ✅ |
| Batched pending-removal drain for large shelves | ✅ |
| SimpleUI bookinfo refresh | ✅ |

PDFs imported through Shelf Sync display the synced series, series index, and
language in Book Information. Android storage aliases are recognized, and Shelf
Sync refreshes SimpleUI's Library when books or cached metadata change. Language
requires an Adapter that includes it in the shelf response.

On Android, shelf downloads stream to a temporary file in the destination folder.
When the server provides a content length, the plugin checks it before publishing
the file. Interrupted downloads are discarded and can be retried.

Plugin 3.1 uses one Adapter 0.2 snapshot for all pages of a regular shelf. If the snapshot expires or a page is invalid, the plugin stops before applying changes. Run Shelf Sync again to get a new snapshot. Older V2 servers retain the overlapping-page checks. A separate membership check precedes cleanup when local removals are pending.

Use **Sync Center → Retry Failed Downloads** when the selected shelf has failed downloads. The plugin stores failed book IDs per server configuration, account and shelf. A retry loads the current shelf, uses current file details and checks storage again. It skips books already available or no longer on the shelf. Retrying never runs the shelf removal queue or local cleanup.

If a manual Shelf Sync encounters errors, its completion dialog stays open and
offers **View issues**. The list shows each affected book and a short next step;
other sync errors are listed separately. When the downloader does not provide
an HTTP status, the dialog says so instead of guessing the cause.

### Quick Actions and gestures

GrimmLink registers **GrimmLink Sync Shelf**, **GrimmLink Sync Pending**, and
**GrimmLink Test Connection** as KOReader system actions. In SimpleUI, create a
custom Quick Action and choose **System Actions**, then select the desired
GrimmLink action. You can also assign these actions to KOReader gestures. The
exact menu labels may vary with the SimpleUI version and translation.

---

### 🗑️ Safe Delete Policy

GrimmLink is intentionally conservative with deletion.

| Action | Result |
|---|---|
| 🗂️ Book removed from a Grimmory shelf | Removed from the synced KOReader shelf on the next sync |
| 🧹 Local cleanup after shelf removal | Removes only GrimmLink-managed local copies inside managed download roots |
| 🚫 Delete from Grimmory library | Not performed by GrimmLink |
| 🚫 Delete arbitrary user files | Not performed by GrimmLink |
| ⚠️ User manually deletes/removes a local KOReader file | Not documented as guaranteed server-side shelf removal unless the device hook is implemented and tested |

> ⚠️ Local-delete → Grimmory shelf removal is not guaranteed. The plugin does not delete books from the Grimmory library.

---

### 📦 Offline Queue

E-readers are not always online. GrimmLink expects that.

When the network is unavailable, GrimmLink can queue:

- 📍 progress updates
- ⏱️ reading sessions
- 📝 metadata changes
- 🗂️ supported shelf-removal API retries

Pending sync replays these queues in smaller follow-up rounds after resume or reconnect, and a failure in one queue no longer prevents the others from retrying.

Pending items can be retried later when the device reconnects.

---

### 📝 Metadata Sync

Enable **Settings → Progress & Tracking → Metadata** and select ratings,
highlights with notes, or bookmarks. With a book open, use **GrimmLink →
This Book → Notes & Bookmarks**. Preview the current book, use **Sync Metadata
Now** to send pending changes, or **Pull Remote Metadata** to fetch changes.
**Pull Web Bookmarks** limits the pull to bookmarks. Pending counts include
items accepted by the Adapter until delivery is confirmed.

- KOReader's five stars map to ten points in Grimmory. GrimmLink preserves
  an exact ten-point score while the corresponding star rating stays unchanged.
- Notes edited after delivery update the existing item. A pending local edit
  defers incoming changes to that item. Incoming items for disabled types wait
  until the type is enabled again.
- EPUB bookmarks retain their native XPointer. The Adapter converts between
  XPointer and CFI. Single-page PDF highlights retain their selection boxes.
  A highlight without usable geometry may appear as a note at the page.
- Grimmory displays highlights as bookmarks with a title, note and supported
  color. Its bookmark API can reject two entries at the same location.
  When an older paired Adapter echoes a new bookmark without its note or
  color, the plugin retries the missing details. The updated Adapter handles
  both calls itself and stores ratings on Grimmory's ten-point scale.
- Manual metadata sync checks for confirmation up to four times after the
  first request. If the Adapter is still working, the edits stay queued for
  the next sync.
- A confirmed remote deletion removes the matching local entry. Removing an
  item locally does not instruct Grimmory to delete a bookmark automatically.

---

### 🌐 Local + Remote Server URLs

GrimmLink supports both a local Adapter V2 URL and a remote Adapter V2 URL.

Typical setup:

```text
Local URL  → http://192.168.x.x:8085
Remote URL → https://your-domain.example.com
```

This is useful when the Adapter is hosted at home and also available through a reverse proxy or tunnel.

> 📡 Note: KOReader does not reliably expose Wi-Fi SSID information across all devices. `home_ssid` should be treated as an optional note / diagnostic hint, not as a reliable automatic routing mechanism.

---

### 🧰 Diagnostics, Backup, and Maintenance

GrimmLink includes maintenance tools for development and real-device testing:

- 🔌 connection diagnostics
- 💾 local settings backup
- 🧪 diagnostics bundle export
- 🐞 debug logging
- 📄 file logging
- 📦 pending queue inspection
- 🕰️ historical reading session import
- ⬆️ update checks

These tools are especially useful when testing on Android-based e-readers, iReader devices, Kobo devices, or desktop KOReader builds.

---

<a id="installation"></a>

## 🚀 Installation

### 1. 📥 Download the plugin

Download `grimmlink.koplugin.zip` from [GitHub Releases](https://github.com/0xstillb/GrimmLink/releases). Use v3.0.0 or later with GrimmLink Adapter V2. If upgrading from v2.x, set the plugin's Server URL to your Adapter base URL and sign in with your KOSync credentials.

### 2. 📂 Extract the plugin

After extraction, the folder should look like this:

```text
grimmlink.koplugin/
├── main.lua
├── _meta.lua
├── plugin_version.lua
├── grimmlink_api_client.lua
├── grimmlink_database.lua
├── grimmlink_shelf_collection.lua
├── grimmlink_shelf_delta.lua
├── grimmlink_shelf_sync.lua
└── ...
```

### 3. 📲 Copy to KOReader plugins folder

Copy the entire folder into KOReader's `plugins` directory.

Common paths:

```text
Android:
/sdcard/koreader/plugins/grimmlink.koplugin

Kobo:
.adds/koreader/plugins/grimmlink.koplugin

Linux desktop:
~/.config/koreader/plugins/grimmlink.koplugin
```

### 4. 🔄 Restart KOReader

Restart KOReader completely.

Then open:

```text
KOReader → Tools / Plugins → GrimmLink
```

---

<a id="configuration"></a>

## ⚙️ Configuration

Open **GrimmLink → Settings → Connection**. Choose **Pair Device** to use an Adapter pairing code without a KOSync login. For a KOSync account, use **KOSync Login**.

> 🔗 Deploy Adapter V2 and connect its Metadata setup to the same Grimmory account you use for KOReader. On first plugin authentication, the Adapter verifies the KOSync key and links that matching account automatically.

### 🔐 KOSync login settings

| Setting | Description |
|---|---|
| Server URL / Local URL | Your Adapter V2 base URL, such as `http://grimmlink.local:8085` |
| Username | KOSync username configured in Grimmory |
| KOSync password | Plain KOSync password configured in Grimmory; the plugin computes its MD5 key. Re-enter it if an older setup stored a digest. |
| Device name | Display name for this KOReader device |

`Test Connection` reuses the current Adapter session for a read-only
authenticated request. If it has no usable session or the Adapter rejects the
token as expired, it requests a new session. If the Local URL has a transport
failure and a different Remote URL is configured, the same test tries that
Remote URL. Each manual test retries Local even if a previous failure caused a
temporary switch to Remote. A successful Local test restores Local for sync.
Each route uses its own sign-in. The connection report identifies
the fallback. The saved log omits both URLs. Diagnostics identifies the
step that ran and checks `/healthcheck` separately when the authenticated request
fails without an HTTP response. The worker transport can also check direct TCP
reachability if both requests time out.

GrimmLink keeps a valid Adapter session in memory even when the request that
follows sign in fails. Direct IPv4 HTTP requests on Android share the session
across queued work. Requests already queued when a sign in fails share that
result. A new action can try to sign in again.

For direct IPv4 HTTP on Android, Test Connection and remote progress pulls
open TCP in KOReader with a short timeout and let a worker wait for the HTTP
response for up to 15 seconds per request. Shelf Sync uses a worker for long
transfers. If the connection or worker cannot start, Test Connection and
progress pulls can try standard LuaSocket with a three-second socket timeout.
Sign-in and progress responses stay in memory during the worker exchange.
Each completed connection test saves the latest result to
`grimmlink-connection.log` in KOReader's data folder and displays the path.
Pull Progress and the Shelf Sync worker also save recent request results to
`grimmlink-sync.log` in the same folder. The reports include route, timing,
sign-in status, and HTTP status. PDF jumps record the target and visible page.
The reports omit server URLs, book identifiers, and response bodies.

The development build filters credential fields, reader proofs, pairing codes
and URLs before writing console messages or saved diagnostics. Review older
logs before sharing them. Existing files are unchanged by the upgrade.

Paired metadata pulls use the reader transport directly. A book ID or hash is
required. A file ID scopes the cursor within that book. Legacy sessions still
support background pulls. A queued upload remains pending until the Adapter
confirms delivery through its receipt.

When Auto pull on open is enabled, GrimmLink checks remote progress by content
hash each time a tracked book opens while online.
A newer or conflicting remote position opens the progress dialog.
From the reader menu, **Sync Reading Progress** shows a waiting message and
offers the remote position when it differs, including when the local position
is newer. For PDFs, **Use Remote** jumps to the exact saved page. Pulls for
the same open book share an active request. If a request
times out, you can try again from the reader menu. The comparison uses saved
locations or the configured page and percentage thresholds, depending on the
book format.

### ✅ Recommended settings

| Setting | Recommended |
|---|---:|
| Auto pull on open | Enabled |
| Auto push on close | Enabled |
| Offline queue | Enabled |
| Ask before Wi-Fi sync | Enabled for e-readers |
| Delta Sync | Automatic with Adapter 0.5 |
| Refresh SimpleUI bookinfo after shelf sync | Enabled if using SimpleUI |

### 🗂️ Optional shelf settings

| Setting | Description |
|---|---|
| Regular shelf sync | Sync selected Grimmory shelves |
| Magic shelf sync | Read-only when available |
| Separate Magic download directory | Destination for Magic-only books |
| Use original filename | Keep server-provided filenames when possible |
| Two-way shelf delete sync | Experimental / implementation-dependent; do not rely on local-delete → server shelf removal unless verified on device |

GrimmLink resolves full or incremental lists for the selected shelves in the background
before planning downloads or applying shelf cleanup. On Android, downloads use
KOReader's built-in HTTP client in a background process.

---

<a id="how-it-works"></a>

## 🔄 How It Works

### 📍 Progress flow

```mermaid
sequenceDiagram
    participant K as KOReader
    participant G as GrimmLink
    participant S as GrimmLink Adapter V2

    K->>G: Open book
    G->>S: Find book by hash
    G->>S: Pull remote progress
    G->>K: Offer / apply progress
    K->>G: Read locally
    K->>G: Close book
    G->>S: Push latest progress
```

### 📦 Offline flow

```mermaid
sequenceDiagram
    participant K as KOReader
    participant G as GrimmLink
    participant Q as Offline Queue
    participant S as GrimmLink Adapter V2

    K->>G: Close book offline
    G->>Q: Save pending progress/session
    K->>G: Reconnect later
    G->>Q: Load pending items
    G->>S: Retry sync
    S->>G: Success
    G->>Q: Clear completed items
```

### 🗂️ Shelf sync flow

```mermaid
sequenceDiagram
    participant G as GrimmLink
    participant S as GrimmLink Adapter V2
    participant D as Device Storage
    participant U as KOReader UI

    G->>S: Fetch selected regular-shelf books
    S-->>G: Return current shelf membership
    G->>D: Compare server shelf with local shelf map

    alt Book already exists locally
        G->>D: Reuse existing GrimmLink-managed file
    else Book is missing locally
        G->>S: Resolve primary hash, then download book file
        G->>D: Save as GrimmLink-managed file
    end

    alt Book was removed from Grimmory shelf
        G->>U: Remove from synced KOReader shelf
        G->>D: Clean up local copy if managed by GrimmLink
    else User manually deletes local KOReader file
        G->>D: Local file is gone
        Note over G,S: Local file removal does not delete the book from Grimmory
    end

    G->>U: Refresh local library / SimpleUI cache
```

Shelf deletion is scoped to **shelf membership** and **GrimmLink-managed local files**. GrimmLink does not delete books from the Grimmory library and does not delete arbitrary user files outside its managed download roots.

---

## 🧩 Adapter V2 API Usage

GrimmLink communicates with **[GrimmLink Adapter V2](https://github.com/0xstillb/grimmlink-adapter)**. The Adapter communicates with stock Grimmory.

Core endpoint groups include:

```text
/api/grimmlink/v2/auth/session
/api/grimmlink/v2/books/resolve?hash={hash}
/api/grimmlink/v2/progress/{hash}?reader=koreader
/api/grimmlink/v2/progress/{hash}
/api/grimmlink/v2/reading-sessions[/batch]
/api/grimmlink/v2/syncs/metadata[/batch]
/api/grimmlink/v2/shelves
/api/grimmlink/v2/magic-shelves
/api/grimmlink/v2/shelf-sync/{kind}/{shelfId}
/api/grimmlink/v2/shelves/{shelfId}/items
/api/grimmlink/v2/shelves/{shelfId}/items/{bookId}
/api/grimmlink/v2/books/{bookId}/hash
/api/grimmlink/v2/books/{bookId}/content?hash={hash}
/api/grimmlink/v2/books/read-statuses
/api/grimmlink/v2/books/{bookId}/status
```

The plugin sends the KOSync username and MD5 key only to `POST /auth/session`. It uses the returned bearer token for subsequent V2 requests. An expired session is renewed when needed. When the Adapter advertises support, a shelf download uses one request with the primary file ID; the Adapter verifies the file before streaming. With older Adapters, the plugin continues to resolve a verified hash first.

```text
x-auth-user: <KOSync username>
x-auth-key: <MD5 of KOSync password>
```

---

## 🧱 Project Structure

```text
grimmlink.koplugin/
├── main.lua                               # KOReader plugin entry point
├── _meta.lua                              # KOReader plugin metadata
├── plugin_version.lua                     # Version/build metadata
├── grimmlink_api_client.lua               # GrimmLink Adapter API client
├── grimmlink_log_privacy.lua              # Shared console and report filters
├── grimmlink_connection_controller.lua    # Connection setup and tests
├── grimmlink_constants.lua                # Defaults and shared constants
├── grimmlink_database.lua                 # Local SQLite storage and queues
├── grimmlink_diagnostics_controller.lua   # Diagnostics, backup, debugging
├── grimmlink_lifecycle_controller.lua     # Open/close/resume lifecycle hooks
├── grimmlink_magic_shelf_controller.lua   # Magic Shelf UI/controller
├── grimmlink_menu_builder.lua             # Settings/menu UI
├── grimmlink_metadata_controller.lua      # Metadata sync orchestration
├── grimmlink_metadata_extractor.lua       # KOReader metadata extraction
├── grimmlink_pending_sync.lua             # Pending queue sync engine
├── grimmlink_progress_controller.lua      # Progress sync logic
├── grimmlink_session_controller.lua       # Reading session tracking
├── grimmlink_shelf_controller.lua         # Shelf controller/UI actions
├── grimmlink_shelf_sync.lua               # Shelf sync planning/download/cleanup
├── grimmlink_updater.lua                  # Release/update checker
├── grimmlink_util.lua                     # Shared helpers
└── test/                                  # Test suite
```

---

<a id="development"></a>

## 🛠️ Development

### 🧪 Run tests

This project includes Lua test specs under `test/`.

Typical command:

```bash
busted test
```

Useful test areas:

```text
test/api_client_spec.lua
test/grimmlink_database_spec.lua
test/grimmlink_deletion_spec.lua
test/grimmlink_matching_spec.lua
test/grimmlink_metadata_extractor_spec.lua
test/grimmlink_pending_sync_spec.lua
test/grimmlink_progress_sync_spec.lua
test/shelf_sync_spec.lua
test/updater_spec.lua
```

### 📱 Real-device testing checklist

Use the [joint release checklist](https://github.com/0xstillb/grimmlink-adapter/blob/main/docs/RELEASE_CHECKLIST.md)
to verify the Adapter image and plugin ZIP together.

Before tagging a stable release, test on at least one real KOReader device:

- ✅ install plugin from a clean KOReader profile
- ✅ connect to GrimmLink Adapter V2 backed by stock Grimmory
- ✅ authenticate successfully
- ✅ open a matched book
- ✅ pull remote progress
- ✅ read and push local progress
- ✅ read offline and confirm queue retry
- ✅ sync a small shelf
- ✅ sync a large shelf
- ✅ cancel a long shelf sync
- ✅ remove a book from a Grimmory shelf and verify local cleanup
- ✅ verify local/manual delete behavior before documenting it as two-way delete
- ✅ confirm server library files are not deleted
- ✅ restart KOReader and verify state is preserved

---

<a id="roadmap"></a>

## 🧭 Roadmap

GrimmLink is actively evolving. Current focus areas:

- 🔁 improve stale-file detection when server book files change
- 📝 expand metadata sync reliability across formats
- 🔐 polish diagnostics and credential redaction
- 🚀 refine release/update workflow

Recently completed stability work:

- ✅ harden large shelf sync on low-power e-readers
- ✅ improve async download behavior across Android/e-ink devices
- ✅ strengthen pending queue handling for edge cases

---

## ⚠️ Known Notes

- 📡 KOReader may not expose Wi-Fi SSID reliably on every device, so network routing should not depend on SSID detection.
- 🧰 Some devices may not include `curl` or `wget`; download behavior should be tested on target hardware.
- 🗂️ Large shelves should be tested on real devices, not only desktop KOReader.
- 📝 Metadata and annotation behavior can vary by book format.
- 🗑️ Local-delete → Grimmory shelf removal should not be advertised as guaranteed until verified with an active KOReader hook and real-device testing.

---

## 🏷️ Version

```text
Version: v4.1.1
Type: release
Commit: 184ddcf
Build: 2026-12-18T14:40:22+07:00
```

---

## 📜 License

Add your project license here.

Recommended options:

- MIT for maximum openness
- GPL-compatible license if you want stronger copyleft alignment
- Project-specific license if Grimmory integration requires one

---

<div align="center">

**📚 GrimmLink**  
_Read in KOReader. Sync with Grimmory. Keep your library moving._

</div>
