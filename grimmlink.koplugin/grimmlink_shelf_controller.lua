local M = {}
local has_device, Device = pcall(require, "device")

function M.install(Grimmlink, deps)
    deps = deps or {}
    local ButtonDialog = deps.ButtonDialog
    local ConfirmBox = deps.ConfirmBox
    local Event = deps.Event
    local FileManager = deps.FileManager
    local InfoMessage = deps.InfoMessage
    local UIManager = deps.UIManager
    local lfs = deps.lfs
    local logger = deps.logger
    local _ = deps._
    local T = deps.T
    local DEFAULTS = deps.DEFAULTS
    local DISK_SPACE_SAFETY_MARGIN_BYTES = deps.DISK_SPACE_SAFETY_MARGIN_BYTES
    local maybeNumber = deps.maybeNumber
    local normalizeShelfType = deps.normalizeShelfType
    local parseDfAvailableBytes = deps.parseDfAvailableBytes
    local safeToString = deps.safeToString
    local shellQuote = deps.shellQuote
    local stableTextHash = deps.stableTextHash

-- ============================================================
-- Async shelf sync — downloads one file at a time, yielding
-- control back to UIManager between each download so the UI
-- stays responsive on weak e-reader CPUs.
-- ============================================================

-- Guard: prevent double-sync.
function Grimmlink:_isShelfSyncRunning()
    return self._shelf_sync_running == true or self._shelf_preview_running == true or self._reading_shelf_write == true
end

-- Show / update the progress InfoMessage for the current download.
-- progress is optional table: {pct=0-100, bytes=N, total=N}
-- When nil, shows "Connecting..." state.
function Grimmlink:_showSyncProgress(idx, total, title, progress)
    -- Close the plan-phase message popup (showShelfSyncMessage) first —
    -- it uses a different widget ref and would otherwise stay on top
    -- of our progress popup, hiding it completely.
    self:closeShelfSyncMessage()

    -- Close previous progress widget.
    if self._shelf_sync_progress_widget then
        self._shelf_sync_progress_widget.dismiss_callback = nil
        pcall(UIManager.close, UIManager, self._shelf_sync_progress_widget)
        self._shelf_sync_progress_widget = nil
    end

    local short_title = title or "?"
    -- Count UTF-8 characters, not bytes, so Thai titles never end mid-character.
    local count = 0
    for pos in short_title:gmatch("()[%z\1-\127\194-\244]") do
        count = count + 1
        if count > 40 then short_title = short_title:sub(1, pos - 1) .. "…" break end
    end

    local lines = {}
    -- Header
    lines[#lines + 1] = T(_("Downloading  %1 / %2"), idx, total)
    lines[#lines + 1] = ""
    lines[#lines + 1] = short_title

    if progress then
        lines[#lines + 1] = ""
        local pct = progress.pct or 0
        local bytes = progress.bytes or 0

        -- Size + percentage on one line:  62%  -  131.2 / 200.8 MB
        if progress.total and progress.total > 0 then
            lines[#lines + 1] = string.format("%d%%  -  %.1f / %.1f MiB",
                pct, bytes / (1024 * 1024), progress.total / (1024 * 1024))
        elseif bytes > 0 then
            lines[#lines + 1] = string.format("%.1f MiB", bytes / (1024 * 1024))
        end
        if progress.verifying then
            lines[#lines + 1] = _("Verifying SHA-256…")
        elseif progress.rate then
            lines[#lines + 1] = string.format("%.2f MiB/s", progress.rate / (1024 * 1024))
        end

        -- Progress bar
        local bar_w = 15
        local filled = math.floor(pct / 100 * bar_w)
        if filled > bar_w then filled = bar_w end
        lines[#lines + 1] = string.rep("\xE2\x96\x88", filled)
                          .. string.rep("\xE2\x96\x91", bar_w - filled)
    else
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Connecting...")
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = string.rep("\xE2\x94\x80", 15)
    lines[#lines + 1] = "\xE2\x96\xB6  " .. _("Tap to cancel") .. "  \xE2\x97\x80"

    local grimmlink_self = self
    local widget = InfoMessage:new{
        text    = table.concat(lines, "\n"),
        timeout = 600,
        dismiss_callback = function()
            grimmlink_self:_confirmCancelSync()
        end,
    }
    self._shelf_sync_progress_widget = widget
    UIManager:show(widget)
    UIManager:forceRePaint()
end

function Grimmlink:_closeSyncProgress()
    if self._shelf_sync_progress_widget then
        self._shelf_sync_progress_widget.dismiss_callback = nil
        pcall(UIManager.close, UIManager, self._shelf_sync_progress_widget)
        self._shelf_sync_progress_widget = nil
    end
    self:closeShelfSyncMessage()
end

-- Update download progress.  progress = {pct, bytes, total}
function Grimmlink:_updateSyncProgressPct(idx, total, title, progress)
    self:_showSyncProgress(idx, total, title, progress)
end

-- Ask user whether to cancel.  Already-downloaded files are kept.
function Grimmlink:_confirmCancelSync()
    if not self._shelf_sync_running then return end
    local grimmlink_self = self
    local box = ConfirmBox:new{
        text = _("Cancel shelf sync?\nBooks already downloaded will be kept."),
        ok_text = _("Cancel sync"),
        cancel_text = _("Continue"),
        ok_callback = function()
            grimmlink_self._shelf_sync_cancelled = true
            local trap = grimmlink_self._shelf_download_trap
            if trap and trap.dismiss_callback then trap.dismiss_callback() end
        end,
    }
    UIManager:show(box)
end

-- Only book IDs are persisted. Every retry resolves current membership and file details.
local function retryKey(plugin, id, kind)
    if not id or not stableTextHash then return nil end
    return "shelf_failed_" .. stableTextHash(table.concat({
        plugin.server_url or "", plugin.remote_url or "", plugin.username or "",
        normalizeShelfType(kind), tostring(id),
    }, "\n"), true)
end

local function failedBooks(plugin, key)
    local ids = key and plugin.db and plugin.db.getPluginSetting and plugin.db:getPluginSetting(key)
    return type(ids) == "table" and ids or {}
end

local function setFailed(plugin, result, id, failed)
    local key = result.retry_key
    if not id or not key or not plugin.db or not plugin.db.savePluginSetting then return end
    local ids = result.retry_ids or failedBooks(plugin, key)
    result.retry_ids = ids
    if ids[tostring(id)] == failed then return end
    ids[tostring(id)] = failed
    plugin.db:savePluginSetting(key, ids)
end

function Grimmlink:failedDownloadCount()
    local selection = self:getActiveShelfSelection()
    local key = selection and retryKey(self, selection.id, selection.type)
    local count = 0
    for _id in pairs(failedBooks(self, key)) do count = count + 1 end
    return count
end

function Grimmlink:retryFailedDownloads(selection)
    selection = selection or self:getActiveShelfSelection()
    local key = selection and retryKey(self, selection.id, selection.type)
    local ids = failedBooks(self, key)
    if not next(ids) then
        self:showMessage(_("No failed downloads on the selected shelf"), 3)
        return
    end
    self:syncShelfNow(false, { selection_override = selection, retry_ids = ids, retry_key = key })
end

function Grimmlink:_recordShelfBookIssue(result, item, reason, display_error)
    if item then setFailed(self, result, item.book_id, true) end
    result.errors = type(result.errors) == "table" and result.errors or {}
    result.errors[#result.errors + 1] = safeToString(display_error or reason or _("Unknown error"))
    result.book_issues = type(result.book_issues) == "table" and result.book_issues or {}
    result.book_issues[#result.errors] = {
        title = item and safeToString(item.title or (item.book and item.book.title) or ""),
        book_id = item and item.book_id,
        reason = safeToString(reason or _("Unknown error")),
    }
end

function Grimmlink:_shelfIssueExplanation(reason)
    local text = safeToString(reason or "")
    local lowered = text:lower()
    local code = tonumber(lowered:match("http%s*:?%s*(%d%d%d)"))
    if lowered:find("invalid filename", 1, true) then
        return _("The book filename could not be used. Check the book title and filename in Grimmory, then sync again.")
    elseif lowered:find("missing bookid", 1, true) then
        return _("The shelf entry has no book identifier. Refresh the shelf in Grimmory, then sync again.")
    elseif lowered:find("failed to delete local", 1, true) then
        return _("The local book could not be removed. Check the storage connection and permissions, then sync again.")
    elseif code == 502 then
        return _("HTTP 502: The server could not complete the download. Check Adapter and Grimmory logs, then try downloading this book directly from Grimmory.")
    elseif code == 503 or code == 504 then
        return T(_("HTTP %1: The server is unavailable or did not respond in time. Check Adapter and Grimmory, then try again."), code)
    elseif code == 401 then
        return _("HTTP 401: Authentication failed. Check the GrimmLink account and connection settings.")
    elseif code == 403 then
        return _("HTTP 403: Access was denied. Check the account's permission to access this book.")
    elseif code == 404 then
        return _("HTTP 404: The requested book or download endpoint was not found. Check the book in Grimmory and the Adapter URL.")
    elseif code then
        return T(_("HTTP %1: The server rejected the download. Check the Adapter and Grimmory logs."), code)
    elseif lowered:find("insufficient storage", 1, true) then
        return text
    elseif lowered:find("timeout", 1, true) or lowered:find("timed out", 1, true) then
        return _("The download timed out. Check the connection and server, then try again.")
    elseif lowered:find("connection refused", 1, true) then
        return _("The server refused the connection. Check that the Adapter is running and reachable.")
    elseif lowered:find("dns", 1, true) then
        return _("The server name could not be resolved. Check the configured URL and network.")
    elseif lowered:find("http error", 1, true) then
        return _("The download returned an HTTP error, but its status code was not available. Check Adapter and Grimmory logs.")
    elseif text ~= "" then
        return text
    end
    return _("The download failed. Check the connection and Adapter logs, then try again.")
end

function Grimmlink:_showShelfSyncIssues(result, page)
    local errors = type(result.errors) == "table" and result.errors or {}
    local book_issues = type(result.book_issues) == "table" and result.book_issues or {}
    local per_page = 5
    local pages = math.max(1, math.ceil(#errors / per_page))
    page = math.max(1, math.min(tonumber(page) or 1, pages))
    local first = (page - 1) * per_page + 1
    local last = math.min(first + per_page - 1, #errors)
    local buttons = {}
    local dialog
    for index = first, last do
        local issue = book_issues[index]
        local label = issue and (type(issue.title) == "string" and issue.title ~= "" and issue.title
            or T(_("Book #%1"), safeToString(issue.book_id or "?")))
            or T(_("Other sync issue %1"), index)
        local detail = issue and (label .. "\n\n" .. self:_shelfIssueExplanation(issue.reason))
            or safeToString(errors[index])
        buttons[#buttons + 1] = {{ text = label, callback = function()
            UIManager:show(InfoMessage:new{ text = detail })
        end }}
    end
    local controls = {}
    if page > 1 then controls[#controls + 1] = { text = _("Previous"), callback = function()
        UIManager:close(dialog)
        self:_showShelfSyncIssues(result, page - 1)
    end } end
    controls[#controls + 1] = { text = _("Close"), callback = function() UIManager:close(dialog) end }
    if page < pages then controls[#controls + 1] = { text = _("Next"), callback = function()
        UIManager:close(dialog)
        self:_showShelfSyncIssues(result, page + 1)
    end } end
    if self:failedDownloadCount()>0 then
        buttons[#buttons+1]={{text=_("Retry Failed Downloads"),callback=function()
            UIManager:close(dialog)
            self:retryFailedDownloads()
        end}}
    end
    buttons[#buttons + 1] = controls
    dialog = ButtonDialog:new{ title = T(_("Shelf sync issues: %1-%2 of %3"), first, last, #errors), buttons = buttons }
    UIManager:show(dialog)
end

function Grimmlink:_combineShelfSyncSummaries(previous, current)
    if not previous then return current end
    local combined = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {}, book_issues = {} }
    for _, source in ipairs({ previous, current }) do
        if source.retry_key and source.retry_selection and source.retry_selection.type == "regular"
            and next(failedBooks(self, source.retry_key)) then
            combined.retry_key, combined.retry_selection = source.retry_key, source.retry_selection
        end
        for _, key in ipairs({ "synced", "skipped", "failed", "deleted" }) do
            combined[key] = combined[key] + (tonumber(source[key]) or 0)
        end
        for index, err in ipairs(source.errors or {}) do
            combined.errors[#combined.errors + 1] = err
            local issue = source.book_issues and source.book_issues[index]
            if issue then combined.book_issues[#combined.errors] = issue end
        end
    end
    combined.cancelled = current.cancelled
    return combined
end

function Grimmlink:_showSyncCompletionSummary(result)
    self:_closeSyncProgress()
    local lines = {}
    local synced  = result.synced or 0
    local skipped = result.skipped or 0
    local deleted = result.deleted or 0
    local failed  = result.failed or 0
    local total   = synced + skipped + deleted + failed
    local errors_count = type(result.errors) == "table" and #result.errors or 0

    if result.cancelled then
        lines[#lines + 1] = _("Shelf Sync Cancelled")
    elseif errors_count > 0 or failed > 0 then
        lines[#lines + 1] = _("Shelf Sync Completed with Errors")
    else
        lines[#lines + 1] = _("Shelf Sync Complete")
    end
    lines[#lines + 1] = "---------------------------"

    if result.cachedAt then lines[#lines+1]=_("Adapter cache").." · "..os.date("%H:%M",result.cachedAt) end
    if result.unique then lines[#lines+1]=T(_("%1 unique books · %2 duplicates"),result.unique,result.duplicates) end
    if total == 0 and not result.cancelled then
        if errors_count > 0 then
            lines[#lines + 1] = _("No changes were applied due to errors.")
        else
            lines[#lines + 1] = _("Everything is up to date.")
        end
    else
        local items = {}
        if synced > 0 then items[#items + 1] = { _("Downloaded"), synced } end
        if skipped > 0 then items[#items + 1] = { _("Skipped"), skipped } end
        if deleted > 0 then items[#items + 1] = { _("Removed"), deleted } end
        if failed > 0 then  items[#items + 1] = { _("Failed"), failed } end
        local max_len = 0
        for _, v in ipairs(items) do
            if #v[1] > max_len then max_len = #v[1] end
        end
        for _, v in ipairs(items) do
            local pad = string.rep(" ", max_len - #v[1] + 2)
            lines[#lines + 1] = "\xE2\x96\xB6 " .. v[1] .. pad .. tostring(v[2])
        end
    end

    if errors_count > 0 and ButtonDialog then
        local dialog
        local buttons = {{
                { text = T(_("View issues (%1)"), errors_count), callback = function()
                    UIManager:close(dialog)
                    self:_showShelfSyncIssues(result, 1)
                end },
                { text = _("Close"), callback = function() UIManager:close(dialog) end },
            }}
        if result.retry_key and next(failedBooks(self, result.retry_key)) then
            table.insert(buttons, {
                { text = _("Retry Failed Downloads"), callback = function()
                    UIManager:close(dialog)
                    local selection = result.retry_selection
                    if selection and result.retry_key == retryKey(self, selection.id, selection.type) then
                        self:retryFailedDownloads(selection)
                    end
                end },
            })
        end
        dialog = ButtonDialog:new{ title = table.concat(lines, "\n"), buttons = buttons }
        UIManager:show(dialog)
        return
    elseif errors_count > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = safeToString(result.errors[1] or "")
    end
    UIManager:show(InfoMessage:new{
        text    = table.concat(lines, "\n"),
        timeout = 8,
    })
end

-- Broadcast sync result so other plugins (e.g. SimpleUI) can react.
function Grimmlink:_broadcastSyncResult(result)
    if self.rememberShelfResult then self:rememberShelfResult(result) end
    if not Event then return end
    local files_changed = (result.synced or 0) > 0 or (result.deleted or 0) > 0
    if not files_changed and not result.bookinfo_cache_updated then return end
    local event_shelf_type = normalizeShelfType(
        (result and result.shelf_type)
        or self._active_sync_shelf_type
        or self.shelf_type
        or "regular"
    )
    local event_download_dir = (result and result.download_dir)
        or self._active_sync_download_dir
        or self:getShelfSyncTargetDownloadDir(event_shelf_type)
    local ev = Event:new("GrimmLinkShelfSyncComplete", {
        synced              = result.synced or 0,
        deleted             = result.deleted or 0,
        skipped             = result.skipped or 0,
        shelf_type          = event_shelf_type,
        download_dir        = event_download_dir,
        metadata_index_path = result.metadata_index_path,
    })
    local function _emit()
        -- SimpleUI can serve the previous item table even after refreshPath,
        -- e.g. for virtual folders or changes within one mtime tick.
        local foldercovers = package.loaded["features/library/sui_foldercovers"]
        if type(foldercovers) == "table" and type(foldercovers.invalidateItemTableCache) == "function" then
            pcall(foldercovers.invalidateItemTableCache)
        end
        local refresh = Event:new("BookMetadataChanged")
        if UIManager and type(UIManager.broadcastEvent) == "function" then
            pcall(UIManager.broadcastEvent, UIManager, refresh)
            if files_changed then pcall(UIManager.broadcastEvent, UIManager, ev) end
            return
        end
        local FM2 = FileManager and FileManager.instance
        if FM2 and type(FM2.handleEvent) == "function" then
            pcall(FM2.handleEvent, FM2, refresh)
            if files_changed then pcall(FM2.handleEvent, FM2, ev) end
        end
    end
    if UIManager and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(0.1, _emit)
    else
        pcall(_emit)
    end
end

function Grimmlink:getShelfSyncTargetDownloadDir(shelf_type)
    local normalized_type = normalizeShelfType(shelf_type)
    if self.shelf_sync and type(self.shelf_sync.resolveDownloadDirForShelfType) == "function" then
        return self.shelf_sync:resolveDownloadDirForShelfType(normalized_type, {
            download_dir = self.download_dir,
            use_separate_magic_download_dir = self.use_separate_magic_download_dir == true,
            magic_download_dir = self.magic_download_dir,
        })
    end
    if normalized_type == "magic" and self.use_separate_magic_download_dir == true then
        return self.magic_download_dir
    end
    return self.download_dir
end

function Grimmlink:getShelfSnapshotSettingKey(shelf_id, shelf_type)
    return "shelf_snapshot_" .. normalizeShelfType(shelf_type) .. "_" .. tostring(shelf_id or "")
end

function Grimmlink:readShelfSnapshotToken(shelf_id, shelf_type)
    if not self.db or type(self.db.getPluginSetting) ~= "function" then
        return nil
    end
    return self.db:getPluginSetting(self:getShelfSnapshotSettingKey(shelf_id, shelf_type))
end

function Grimmlink:saveShelfSnapshotToken(shelf_id, shelf_type, token)
    if not token or token == "" then
        return false
    end
    return self:saveSetting(self:getShelfSnapshotSettingKey(shelf_id, shelf_type), token)
end

local function addShelfIdToSet(set, shelf_id)
    local normalized_id = maybeNumber(shelf_id) or shelf_id
    if normalized_id ~= nil then
        set[tostring(normalized_id)] = true
    end
end

function Grimmlink:getSelectedShelfIdsByType(active_selection)
    local selected = { regular = {}, magic = {} }
    if self.getShelfSelections then
        for _,s in ipairs(self:getShelfSelections()) do addShelfIdToSet(selected[s.type], s.id) end
        if active_selection then addShelfIdToSet(selected[active_selection.type or "regular"],active_selection.id) end
        return selected
    end
    if self.sync_regular_shelf_enabled == true then
        addShelfIdToSet(selected.regular, self.selected_regular_shelf_id)
    end
    if self.sync_magic_shelf_enabled == true then
        addShelfIdToSet(selected.magic, self.selected_magic_shelf_id)
    end
    if type(active_selection) == "table" and active_selection.id ~= nil then
        addShelfIdToSet(selected[normalizeShelfType(active_selection.type)], active_selection.id)
    end
    return selected
end

function Grimmlink:getActiveShelfSelection()
    local saved=self.savedShelves and self:savedShelves()
    if saved then return saved[1] end
    local regular_enabled = self.sync_regular_shelf_enabled == true and self.selected_regular_shelf_id ~= nil
    local magic_enabled = self.sync_magic_shelf_enabled == true and self.selected_magic_shelf_id ~= nil

    if regular_enabled and magic_enabled then
        return {
            id = self.selected_regular_shelf_id,
            name = self.selected_regular_shelf_name or self.shelf_name,
            type = "regular",
            note = "both_enabled_partial",
        }
    end
    if regular_enabled then
        return {
            id = self.selected_regular_shelf_id,
            name = self.selected_regular_shelf_name or self.shelf_name,
            type = "regular",
        }
    end
    if magic_enabled then
        return {
            id = self.selected_magic_shelf_id,
            name = self.selected_magic_shelf_name,
            type = "magic",
        }
    end

    if self.shelf_id ~= nil then
        return {
            id = self.shelf_id,
            name = self.shelf_name,
            type = normalizeShelfType(self.shelf_type),
        }
    end

    return nil
end

function Grimmlink:getAvailableDiskBytes(path)
    local target = safeToString(path)
    if target == "" then
        return nil
    end

    local dir_attr = lfs and lfs.attributes and lfs.attributes(target) or nil
    if not dir_attr then
        local parent = target:match("^(.*)/[^/]+$")
        if parent and parent ~= "" then
            target = parent
        end
    elseif dir_attr.mode ~= "directory" then
        local parent = target:match("^(.*)/[^/]+$")
        if parent and parent ~= "" then
            target = parent
        end
    end

    local loaded,ffiUtil=pcall(require,"ffi/util")
    if loaded and ffiUtil.df then
        local ok,_,_,available=pcall(ffiUtil.df,target)
        if ok and type(available)=="number" then return available end
    end
    local handle = io.popen("df -Pk " .. shellQuote(target) .. " 2>/dev/null")
    if not handle then
        return nil
    end
    local output = handle:read("*a")
    handle:close()
    return parseDfAvailableBytes(output)
end

function Grimmlink:checkDiskSpaceForShelfItem(item, active_download_dir)
    local book = item and item.book or nil
    local size_kb = book and tonumber(book.fileSizeKb) or nil
    if not size_kb or size_kb <= 0 then
        return true, nil, nil, "size_unavailable"
    end

    local resolved_dir = active_download_dir
    if self.shelf_sync and type(self.shelf_sync.resolveDownloadDir) == "function" then
        resolved_dir = self.shelf_sync:resolveDownloadDir(active_download_dir)
    end
    local available_bytes = self:getAvailableDiskBytes(resolved_dir or active_download_dir or self.download_dir)
    if not available_bytes then
        return true, nil, nil, "space_unavailable"
    end

    local required_bytes = math.floor(size_kb * 1024) * ((self.api and self.api.reader_route) and 2 or 1) + DISK_SPACE_SAFETY_MARGIN_BYTES
    if available_bytes < required_bytes then
        return false, available_bytes, required_bytes, "insufficient_space"
    end
    return true, available_bytes, required_bytes, nil
end

function Grimmlink:syncShelfNow(silent, opts)
    opts = type(opts) == "table" and opts or {}
    local selection_override = type(opts.selection_override) == "table" and opts.selection_override or nil
    local suppress_completion_summary = opts.suppress_completion_summary == true
    local on_complete = type(opts.on_complete) == "function" and opts.on_complete or nil
    local previous_summary = type(opts._previous_shelf_summary) == "table" and opts._previous_shelf_summary or nil
    local function summaryResult(result)
        return self:_combineShelfSyncSummaries(previous_summary, result)
    end
    local planning_state = type(opts._planning_state) == "table" and opts._planning_state or nil
    local planning_resume = planning_state ~= nil
    if opts.collection and not opts.collection.valid() then return end
    local fetched_books = opts._fetched_books
    if self.api and self.api.getShelfChanges and not planning_resume and not fetched_books then
        return self:syncCollection(silent,opts)
    end
    local features = self:adapterFeatures()

    if not planning_resume and not self:requireReady({ require_api = true, silent = silent }) then
        return nil
    end
    if not self.shelf_sync_enabled then
        if not silent then
            self:showMessage(_("Shelf Sync is disabled. Enable it first."), 3)
        end
        return nil
    end
    if not self.shelf_sync or type(self.shelf_sync.prepareSyncPlan) ~= "function" then
        if not silent then
            self:showMessage(_("Shelf sync module unavailable"), 3)
        end
        return nil
    end
    if self:_isShelfSyncRunning() and not planning_resume then
        if not silent then self:showMessage(_("Shelf sync is already running."), 2) end
        return nil
    end
    local selection = selection_override
    local followup_selection = type(opts._followup_selection) == "table" and opts._followup_selection or nil
    if not selection then
        local regular_enabled = self.sync_regular_shelf_enabled == true and self.selected_regular_shelf_id ~= nil
        local magic_enabled = self.sync_magic_shelf_enabled == true and self.selected_magic_shelf_id ~= nil
            and not (features and features.magicShelfSync == false)
        if regular_enabled and magic_enabled then
            selection = {
                id = self.selected_regular_shelf_id,
                name = self.selected_regular_shelf_name or self.shelf_name,
                type = "regular",
            }
            followup_selection = {
                id = self.selected_magic_shelf_id,
                name = self.selected_magic_shelf_name,
                type = "magic",
            }
            suppress_completion_summary = true
            self:logInfo("GrimmLink: both regular and magic shelf sync are enabled; running regular first then magic")
        else
            selection = self:getActiveShelfSelection()
        end
    end

    if not selection or not selection.id then
        if not silent then
            self:showMessage(_("No shelf selected. Go to Shelf Sync -> Select Shelf."), 3)
        end
        return nil
    end

    local active_shelf_id = selection.id
    local active_shelf_name = selection.name and selection.name ~= "" and selection.name or tostring(selection.id)
    local active_shelf_type = normalizeShelfType(selection.type)
    local key = retryKey(self, active_shelf_id, active_shelf_type)
    if opts.retry_ids and (not key or key ~= opts.retry_key) then return end
    if features and ((active_shelf_type == "regular" and features.regularShelfList == false)
        or (active_shelf_type == "magic" and features.magicShelfSync == false)) then
        if not silent then self:showMessage(_("This shelf type is unavailable on the connected Adapter."), 4) end
        return
    end
    local active_download_dir = self:getShelfSyncTargetDownloadDir(active_shelf_type)

    if active_shelf_type == "magic" and self.use_separate_magic_download_dir then
        if not active_download_dir or active_download_dir == "" then
            if not silent then
                self:showMessage(_("Magic Shelf directory cannot be created"), 4)
            end
            return nil
        end
        local valid_magic_dir, _, validation_reason = self:validateMagicDownloadDirectory(active_download_dir)
        if not valid_magic_dir then
            if not silent then
                self:showMagicDirectoryValidationError(validation_reason)
            end
            return nil
        end
    end
    if opts.reviewed and not planning_resume then self._shelf_sync_cancelled = false end
    if not planning_resume and not fetched_books then
        if not self:isOnline() then
            if not silent then
                self:showMessage(_("No network connection"), 3)
            end
            return nil
        end
        if not self:refreshApiClient() then
            if not silent then
                self:showMessage(_("Connection not ready"), 3)
            end
            return nil
        end
    end
    self._active_sync_shelf_type = active_shelf_type
    self._active_sync_download_dir = active_download_dir
    self._shelf_sync_running = true
    if not planning_resume and not fetched_books then
        self._shelf_sync_cancelled = false
    end

    if not silent and not planning_resume and not fetched_books then
        local prefix = active_shelf_type == "magic" and _("Syncing Magic Shelf: %1") or _("Syncing Regular Shelf: %1")
        self:showShelfSyncMessage(T(prefix, active_shelf_name), 2)
    end

    local remote_delete_sync = not opts.collection and not opts.retry_ids and self.two_way_shelf_delete_sync
        and not (features and features.regularShelfMembershipWrite == false)
    local previous_snapshot_token = not opts.reviewed and self:readShelfSnapshotToken(active_shelf_id, active_shelf_type)
    local preloaded_remote_books = fetched_books
    local cached_books_age = nil
    if not opts.retry_ids and self.shelf_fast_sync_enabled and not remote_delete_sync and not planning_resume and not preloaded_remote_books then
        preloaded_remote_books, cached_books_age = self:getCachedShelfBooks(active_shelf_id, active_shelf_type, self.shelf_fast_sync_cache_seconds or 15)
        if preloaded_remote_books and not silent then
            self:showShelfSyncMessage(T(_("Fast Sync: using cached shelf data (%1s old)"), math.max(0, math.floor(tonumber(cached_books_age) or 0))), 2)
        end
    end

    if not planning_resume and not preloaded_remote_books and (self:canRunAdapterTask() or (self.api and self.api.getCapabilities)) then
        self:runAdapterRequest(function(api)
            local detected = features or (api.getCapabilities and api:getCapabilities())
            if detected and ((detected.regularShelfList == false and active_shelf_type == "regular")
                or (detected.magicShelfSync == false and active_shelf_type == "magic")) then
                return false, "Shelf type unavailable", 501, { features = detected }
            end
            local ok, books, code = api:getShelfBooks(active_shelf_id, active_shelf_type,
                detected and detected.shelfSnapshotV1)
            return ok, books, code, { features = detected }
        end, function(success, books, _code, details)
            if not features then self:rememberAdapterFeatures(details and details.features) end
            if details and details.features and details.features.magicShelfSync == false then
                followup_selection = nil
                suppress_completion_summary = opts.suppress_completion_summary == true
            end
            self._shelf_sync_running = false
            self._active_sync_shelf_type = nil
            self._active_sync_download_dir = nil
            if success and not self._shelf_sync_cancelled then
                local resume_opts = {}
                for key, value in pairs(opts) do resume_opts[key] = value end
                resume_opts.selection_override = selection
                resume_opts._fetched_books = books
                resume_opts._followup_selection = followup_selection
                resume_opts.suppress_completion_summary = suppress_completion_summary
                self:syncShelfNow(silent, resume_opts)
                return
            end
            local result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {},
                shelf_type = active_shelf_type, download_dir = active_download_dir }
            if success == nil or self._shelf_sync_cancelled then
                result.cancelled = true
            else
                result.errors[1] = T(_("Failed to fetch shelf books: %1"), safeToString(books))
            end
            if not silent then self:_showSyncCompletionSummary(summaryResult(result)) end
            self:_broadcastSyncResult(result)
            if on_complete then pcall(on_complete, result) end
        end, nil, false, false, "shelf_books")
        return nil
    end

    local process_pending_shelf_removals = nil
    if self.pending_sync and type(self.pending_sync.processPendingShelfRemovals) == "function" then
        process_pending_shelf_removals = function(payload)
            payload = payload or {}
            payload.shelf_sync = self.shelf_sync
            payload.mark_only = true
            payload.retry_cooldown_seconds = self.pending_shelf_removal_retry_cooldown_seconds
            return self.pending_sync:processPendingShelfRemovals(self, payload)
        end
    end

    -- Phase 1: Plan (classify books — fast, no large I/O).
    local ok_plan, plan_or_err = pcall(function()
        return self.shelf_sync:prepareSyncPlan({
            retry_ids = opts.retry_ids, collection = opts.collection,
            shelf_id = active_shelf_id,
            shelf_type = active_shelf_type,
            download_dir = active_download_dir,
            use_original_filename = self.shelf_use_original_filename,
            remote_delete_sync = remote_delete_sync,
            delete_sdr = self.delete_sdr_on_book_delete,
            previous_snapshot_token = previous_snapshot_token,
            is_cancelled = function()
                return self._shelf_sync_cancelled == true
            end,
            preloaded_remote_books = preloaded_remote_books,
            on_progress = function(msg)
                if not silent then self:showShelfSyncMessage(safeToString(msg), 2) end
            end,
            on_fetched_remote_books = function(remote_books)
                if not opts.collection and self.shelf_fast_sync_enabled and type(remote_books) == "table" then
                    self:setShelfBooksCache(active_shelf_id, active_shelf_type, remote_books)
                end
            end,
            process_pending_shelf_removals = process_pending_shelf_removals,
            selected_shelf_ids_by_type = self:getSelectedShelfIdsByType(selection),
            plan_state = planning_state,
            plan_batch_size = math.max(
                10,
                tonumber(opts.plan_batch_size)
                    or tonumber(self.shelf_plan_batch_size)
                    or DEFAULTS.shelf_plan_batch_size
            ),
        })
    end)
    if not ok_plan then
        self._shelf_sync_running = false
        self._active_sync_shelf_type = nil
        self._active_sync_download_dir = nil
        local err_text = safeToString(plan_or_err)
        self:logErr("GrimmLink shelf sync plan crashed:", err_text)
        if not silent then
            self:_closeSyncProgress()
            if previous_summary then
                self:_showSyncCompletionSummary(summaryResult({ errors = { T(_("Shelf sync failed:\n%1"), err_text) } }))
            else
                self:showShelfSyncMessage(T(_("Shelf sync failed:\n%1"), err_text), 5)
            end
        end
        return nil
    end
    if type(plan_or_err) == "table" and type(plan_or_err.plan_state) == "table" then
        local planning_result = type(plan_or_err.result) == "table" and plan_or_err.result or {
            synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {},
        }
        planning_result.shelf_type = active_shelf_type
        planning_result.download_dir = active_download_dir

        if self._shelf_sync_cancelled or planning_result.cancelled then
            planning_result.cancelled = true
            self._shelf_sync_running = false
            self._active_sync_shelf_type = nil
            self._active_sync_download_dir = nil
            if not silent and not suppress_completion_summary then
                self:_showSyncCompletionSummary(summaryResult(planning_result))
            end
            if not opts.collection then self:_broadcastSyncResult(planning_result) end
            if on_complete then
                pcall(on_complete, planning_result)
            end
            return nil
        end

        if not silent then
            self:showShelfSyncMessage(T(
                _("Planning shelf queue %1 / %2"),
                tonumber(planning_result.planning_done) or 0,
                tonumber(planning_result.planning_total) or 0
            ), 2)
        end

        UIManager:scheduleIn(0.01, function()
            self._shelf_sync_running = false
            self._active_sync_shelf_type = nil
            self._active_sync_download_dir = nil
            self:syncShelfNow(silent, {
                selection_override = selection,
                suppress_completion_summary = suppress_completion_summary,
                on_complete = on_complete,
                _planning_state = plan_or_err.plan_state,
                reviewed = opts.reviewed,
                allow_pending = opts.allow_pending,
                allow_cleanup = opts.allow_cleanup,
                retry_ids = opts.retry_ids, collection = opts.collection,
                retry_key = opts.retry_key,
                _followup_selection = followup_selection,
                _previous_shelf_summary = previous_summary,
                plan_batch_size = opts.plan_batch_size,
                cleanup_batch_size = opts.cleanup_batch_size,
                pending_removal_drain_max_rounds = opts.pending_removal_drain_max_rounds,
            })
        end)
        return nil
    end

    local plan   = plan_or_err
    local result = plan.result
    local queue  = plan.download_queue or {}
    if plan.cleanup then plan.cleanup.allow_cleanup = opts.allow_cleanup end
    local total  = #queue
    result.retry_key = key
    result.retry_selection = selection
    if not (opts.collection and #opts.collection.paused>0) and plan.cleanup and not result.cancelled and not cached_books_age and not result.snapshot_unchanged
        and #(result.errors or {}) == 0 and key and self.db and self.db.savePluginSetting then
        -- Prune entries already satisfied locally or no longer on the shelf.
        local ids = failedBooks(self, key)
        if next(ids) then
            local remaining = {}
            for _, item in ipairs(queue) do
                if ids[tostring(item.book_id)] then remaining[tostring(item.book_id)] = true end
            end
            self.db:savePluginSetting(key, remaining)
            result.retry_ids = remaining
        end
    end
    local downloaded_files_to_refresh = plan.cleanup and plan.cleanup.downloaded_files_to_refresh or {}
    local downloaded_files_to_refresh_set = plan.cleanup and plan.cleanup.downloaded_files_to_refresh_set or {}
    result.shelf_type = active_shelf_type
    result.download_dir = active_download_dir
    local grimmlink_self = self

    local function shouldSkipExpensivePostSyncWork()
        return result.snapshot_unchanged == true
            and (tonumber(result.synced) or 0) <= 0
            and (tonumber(result.deleted) or 0) <= 0
    end

    local function runPendingShelfRemovalDrain(done_callback)
        if type(done_callback) ~= "function" then
            return
        end
        if not remote_delete_sync
            or not grimmlink_self.pending_sync
            or type(grimmlink_self.pending_sync.processPendingShelfRemovals) ~= "function" then
            done_callback()
            return
        end

        local drain_batch_size = math.max(1, math.floor(tonumber(opts.pending_removal_drain_batch_size) or 4))
        if drain_batch_size > 25 then
            drain_batch_size = 25
        end
        local rounds_left = math.max(1, tonumber(opts.pending_removal_drain_max_rounds) or 24)
        local function drainStep()
            if grimmlink_self._shelf_sync_cancelled then
                done_callback()
                return
            end

            local counters = {}
            local drain_result = { deleted = 0, failed = 0, errors = {} }
            local ok = grimmlink_self.pending_sync:processPendingShelfRemovals(grimmlink_self, {
                shelf_sync = grimmlink_self.shelf_sync,
                shelf_id = active_shelf_id,
                shelf_type = active_shelf_type,
                download_dir = active_download_dir,
                delete_sdr = grimmlink_self.delete_sdr_on_book_delete,
                retry_cooldown_seconds = grimmlink_self.pending_shelf_removal_retry_cooldown_seconds,
                max_entries = drain_batch_size,
                allow_pending = opts.allow_pending,
                counters = counters,
                result = drain_result,
            })
            if ok then
                result.deleted = (tonumber(result.deleted) or 0) + (tonumber(drain_result.deleted) or 0)
                result.failed = (tonumber(result.failed) or 0) + (tonumber(drain_result.failed) or 0)
                for _, err in ipairs(drain_result.errors or {}) do
                    result.errors[#result.errors + 1] = err
                end
            end

            rounds_left = rounds_left - 1
            local processed = tonumber(counters.processed) or 0
            local pending_total = tonumber(counters.pending_total) or 0
            if rounds_left > 0 and processed > 0 and pending_total > 0 and not grimmlink_self._shelf_sync_cancelled then
                UIManager:scheduleIn(0.05, drainStep)
                return
            end
            done_callback()
        end

        UIManager:scheduleIn(0.01, drainStep)
    end

    local function runCleanupPhaseAsync(done_callback, mute_progress)
        if type(done_callback) ~= "function" then
            return
        end
        if not plan.cleanup or not plan.cleanup.remote_delete_sync then
            done_callback()
            return
        end

        if not grimmlink_self.shelf_sync or type(grimmlink_self.shelf_sync.runCleanupPhaseBatch) ~= "function" then
            pcall(function()
                grimmlink_self.shelf_sync:runCleanupPhase(plan.cleanup, result, function(msg)
                    if not mute_progress and not silent then
                        grimmlink_self:showShelfSyncMessage(safeToString(msg), 2)
                    end
                end)
            end)
            done_callback()
            return
        end

        local cleanup_state = nil
        local cleanup_batch_size = math.max(10, tonumber(opts.cleanup_batch_size) or 40)
        local function cleanupStep()
            if grimmlink_self._shelf_sync_cancelled then
                done_callback()
                return
            end
            local ok_batch, next_state, done = pcall(function()
                local state, batch_done = grimmlink_self.shelf_sync:runCleanupPhaseBatch(
                    plan.cleanup,
                    result,
                    cleanup_state,
                    cleanup_batch_size,
                    function(msg)
                        if not mute_progress and not silent then
                            grimmlink_self:showShelfSyncMessage(safeToString(msg), 2)
                        end
                    end
                )
                return state, batch_done
            end)
            if not ok_batch then
                logger.warn("GrimmLink: cleanup batch crashed")
                done_callback()
                return
            end
            cleanup_state = next_state
            if done then
                done_callback()
                return
            end
            UIManager:scheduleIn(0.05, cleanupStep)
        end

        local sync = grimmlink_self.shelf_sync
        if sync.needsCleanupVerification and sync:needsCleanupVerification(plan.cleanup) then
            -- Downloads may have taken minutes. Never delete using membership from an old plan.
            grimmlink_self:runAdapterRequest(function(api)
                return api:getShelfBooks(active_shelf_id, active_shelf_type, features and features.shelfSnapshotV1)
            end, function(ok, books)
                if not ok or type(books) ~= "table" or grimmlink_self._shelf_sync_cancelled then
                    result.errors[#result.errors + 1] = _("Shelf could not be verified. Local cleanup skipped.")
                    done_callback()
                    return
                end
                local keep = {}
                for _, book in ipairs(books) do keep[tostring(book.bookId)] = true end
                plan.cleanup.verified_members = keep
                UIManager:scheduleIn(0.01, cleanupStep)
            end, nil, false, false, "shelf_cleanup_check")
        else
            UIManager:scheduleIn(0.01, cleanupStep)
        end
    end

    local function runPostSyncMetadataIndexUpdate(done_callback)
        if type(done_callback) ~= "function" then
            return
        end
        local unchanged = shouldSkipExpensivePostSyncWork()
        if unchanged and silent then
            result.metadata_index_path = nil
            done_callback()
            return
        end

        UIManager:scheduleIn(0.01, function()
            local index_path
            if not unchanged then
                local resolved_dir = grimmlink_self.shelf_sync:resolveDownloadDir(active_download_dir)
                pcall(function()
                    index_path = grimmlink_self.shelf_sync:writeMetadataIndex(nil, resolved_dir)
                end)
            end
            -- A manual sync can restore rows overwritten by a previous cover scan.
            local ok, counts = pcall(grimmlink_self.shelf_sync.upsertBookInfoCache, grimmlink_self.shelf_sync, nil)
            if not ok then
                logger.warn("GrimmLink: could not apply shelf metadata to book info cache:", counts)
            elseif type(counts) == "table" then
                result.bookinfo_cache_updated = (counts.updated or 0) + (counts.inserted or 0) > 0
            end
            result.metadata_index_path = index_path
            done_callback()
        end)
    end

    if result.cancelled then
        self._shelf_sync_running = false
        self._active_sync_shelf_type = nil
        self._active_sync_download_dir = nil
        if not silent and not suppress_completion_summary then
            self:_showSyncCompletionSummary(summaryResult(result))
        end
        if not opts.collection then self:_broadcastSyncResult(result) end
        if on_complete then
            pcall(on_complete, result)
        end
        return nil
    end

    -- Nothing to download → finish immediately.
    if total == 0 then
        local function finalizeNoDownloadSync()
            result.bookinfo_refresh = result.bookinfo_refresh or { total = 0, refreshed = 0, failed = 0 }
            if not result.cancelled and not opts.collection and result.snapshot_token and active_shelf_id then
                grimmlink_self:saveShelfSnapshotToken(active_shelf_id, active_shelf_type, result.snapshot_token)
            end
            grimmlink_self._shelf_sync_running = false
            grimmlink_self._active_sync_shelf_type = nil
            grimmlink_self._active_sync_download_dir = nil
            if not silent and not suppress_completion_summary then
                grimmlink_self:_showSyncCompletionSummary(summaryResult(result))
            end
            if not opts.collection then grimmlink_self:_broadcastSyncResult(result) end
            if followup_selection and followup_selection.id and not grimmlink_self._shelf_sync_cancelled then
                UIManager:scheduleIn(0.2, function()
                    grimmlink_self:syncShelfNow(silent, {
                        selection_override = followup_selection,
                        suppress_completion_summary = false,
                        _previous_shelf_summary = summaryResult(result),
                        on_complete = on_complete,
                    })
                end)
                return
            end
            if on_complete then
                pcall(on_complete, result)
            end
        end

        if not silent then
            grimmlink_self:showShelfSyncMessage(_("Finalizing shelf sync..."), 2)
        end
        runPendingShelfRemovalDrain(function()
            runCleanupPhaseAsync(function()
                runPostSyncMetadataIndexUpdate(function()
                    result.bookinfo_refresh = { total = 0, refreshed = 0, failed = 0 }
                    finalizeNoDownloadSync()
                end)
            end, false)
        end)
        return nil
    end

    local use_native = self:canRunAdapterTask()
    local is_android = has_device and type(Device.isAndroid) == "function" and Device:isAndroid()
    local use_async = not (use_native and is_android) and self.api:isAsyncDownloadAvailable()
    if not use_async and not use_native and not silent then
        self:showShelfSyncMessage(_("Async downloader unavailable; this device may feel less responsive during downloads."), 4)
    end

    -- Phase 2: Download loop.
    local idx = 0
    local active_handle  = nil  -- current curl download handle (async mode)
    local startNextDownload
    local handleCancel

    -- Helper: build progress info table from byte counts.
    local function fmtProgress(bytes_so_far, total_bytes)
        local info = { bytes = bytes_so_far or 0 }
        if total_bytes and total_bytes > 0 then
            info.total = total_bytes
            info.pct = math.min(100, math.floor(bytes_so_far / total_bytes * 100))
        else
            info.pct = 0
        end
        return info
    end

    local function finalizeSyncState()
        if result and not result.cancelled and not opts.collection and result.snapshot_token and active_shelf_id then
            grimmlink_self:saveShelfSnapshotToken(active_shelf_id, active_shelf_type, result.snapshot_token)
        end
        grimmlink_self._shelf_sync_running = false
        grimmlink_self._active_sync_shelf_type = nil
        grimmlink_self._active_sync_download_dir = nil
        if not silent and not suppress_completion_summary then
            grimmlink_self:_showSyncCompletionSummary(summaryResult(result))
        end
        if not opts.collection then grimmlink_self:_broadcastSyncResult(result) end
        if followup_selection and followup_selection.id and not grimmlink_self._shelf_sync_cancelled then
            UIManager:scheduleIn(0.2, function()
                grimmlink_self:syncShelfNow(silent, {
                    selection_override = followup_selection,
                    suppress_completion_summary = false,
                    _previous_shelf_summary = summaryResult(result),
                    on_complete = on_complete,
                })
            end)
            return
        end
        if on_complete then
            pcall(on_complete, result)
        end
    end

    local function disableAsyncForThisSync(reason, persist_for_session)
        if not use_async then
            return
        end
        use_async = false
        result.async_fallback = {
            used = true,
            reason = safeToString(reason or "async_disabled"),
        }
        if persist_for_session and grimmlink_self.api then
            grimmlink_self.api._async_available = false
        end
        logger.warn("GrimmLink: disabling async downloader for this sync:", result.async_fallback.reason)
        if not silent and not use_native then
            grimmlink_self:showShelfSyncMessage(
                _("Async download became unavailable; falling back to blocking downloads."),
                4
            )
        end
    end

    local function runPostSyncBookInfoRefresh(done_callback)
        if type(done_callback) ~= "function" then
            return
        end

        if not grimmlink_self.refresh_bookinfo_after_shelf_sync then
            result.bookinfo_refresh = { total = 0, refreshed = 0, failed = 0, skipped = true }
            done_callback()
            return
        end
        if type(downloaded_files_to_refresh) ~= "table" or #downloaded_files_to_refresh == 0 then
            result.bookinfo_refresh = { total = 0, refreshed = 0, failed = 0 }
            done_callback()
            return
        end
        if not grimmlink_self.shelf_sync or type(grimmlink_self.shelf_sync.refreshBookInfoForFile) ~= "function" then
            result.bookinfo_refresh = {
                total = #downloaded_files_to_refresh,
                refreshed = 0,
                failed = #downloaded_files_to_refresh,
                skipped = true,
                error = "refresh_api_unavailable",
            }
            logger.warn("GrimmLink: shelf sync book-info refresh API unavailable")
            done_callback()
            return
        end

        local refresh_batch_size = math.floor(tonumber(grimmlink_self.refresh_bookinfo_batch_size) or 20)
        if refresh_batch_size < 1 then refresh_batch_size = 1 end
        if refresh_batch_size > 200 then refresh_batch_size = 200 end

        local refresh_result = { total = #downloaded_files_to_refresh, refreshed = 0, failed = 0, errors = {} }
        local refresh_index = 0
        if not silent then
            grimmlink_self:showShelfSyncMessage(_("Refreshing book info..."), 2)
        end

        local function processNextBatch()
            if grimmlink_self._shelf_sync_cancelled then
                result.bookinfo_refresh = refresh_result
                done_callback()
                return
            end

            local batch_processed = 0
            while refresh_index < #downloaded_files_to_refresh and batch_processed < refresh_batch_size do
                refresh_index = refresh_index + 1
                batch_processed = batch_processed + 1
                local file_path = downloaded_files_to_refresh[refresh_index]
                local ok_refresh, method_name, refresh_err = grimmlink_self.shelf_sync:refreshBookInfoForFile(file_path, {})
                if ok_refresh then
                    refresh_result.refreshed = refresh_result.refreshed + 1
                else
                    refresh_result.failed = refresh_result.failed + 1
                    refresh_result.errors[#refresh_result.errors + 1] = {
                        file_path = file_path,
                        method = method_name,
                        error = refresh_err,
                    }
                end
            end

            if not silent then
                grimmlink_self:showShelfSyncMessage(T(_("Refreshing covers %1 / %2"), refresh_index, refresh_result.total), 2)
            end

            if refresh_index >= #downloaded_files_to_refresh then
                result.bookinfo_refresh = refresh_result
                if not silent then
                    if refresh_result.failed > 0 then
                        grimmlink_self:showShelfSyncMessage(
                            _("Shelf sync complete. Some covers may need manual refresh."),
                            4
                        )
                    else
                        grimmlink_self:showShelfSyncMessage(_("Book info refresh complete"), 2)
                    end
                end
                done_callback()
                return
            end

            UIManager:scheduleIn(0.05, processNextBatch)
        end

        UIManager:scheduleIn(0.05, processNextBatch)
    end

    local function runBlockingDownloadForItem(item, post_delay_seconds)
        UIManager:nextTick(function()
            local book = item.book or {}
            local dl_opts = {
                expected_size_kb = book.fileSizeKb,
                downloaded_files_to_refresh = downloaded_files_to_refresh,
                downloaded_files_to_refresh_set = downloaded_files_to_refresh_set,
                on_progress = function(bytes_so_far, total_bytes_est)
                    if grimmlink_self._shelf_sync_cancelled then
                        return true
                    end
                    if not silent then
                        grimmlink_self:_updateSyncProgressPct(
                            idx, total, item.title,
                            fmtProgress(bytes_so_far, total_bytes_est))
                    end
                end,
                is_cancelled = function()
                    return grimmlink_self._shelf_sync_cancelled
                end,
            }
            local ok_call, download_ok, dl_err = pcall(function()
                return grimmlink_self.shelf_sync:executeDownload(
                    item, plan.cleanup.shelf_id, plan.cleanup.sync_start, dl_opts)
            end)

            if grimmlink_self._shelf_sync_cancelled then
                handleCancel()
                return
            end

            if ok_call and download_ok then
                setFailed(grimmlink_self, result, item.book_id, nil)
                result.synced = result.synced + 1
                if not silent then
                    local est = (book.fileSizeKb or 0) * 1024
                    grimmlink_self:_updateSyncProgressPct(
                        idx, total, item.title, fmtProgress(est, est))
                end
            else
                result.failed = result.failed + 1
                local failure_reason = ok_call and dl_err or download_ok
                local err = "Download failed bookId=" .. tostring(item.book_id)
                    .. ": " .. safeToString(failure_reason or "unknown error")
                grimmlink_self:_recordShelfBookIssue(result, item, failure_reason, err)
                logger.warn("GrimmLink:", err)
            end
            UIManager:scheduleIn(post_delay_seconds or 0.1, startNextDownload)
        end)
    end

    local function runNativeDownloadForItem(item)
        local stage = item.dest_path .. ".grimmlink-download"
        local trap = {}
        self._shelf_download_trap = trap
        local total_bytes = (tonumber(item.book and item.book.fileSizeKb) or 0) * 1024
        local download_opts = { request_timeout = 30 }
        if not silent and lfs then
            local clock = require("socket").gettime
            local started, offset, verifying = clock(), 0, false
            download_opts.on_transfer = function(prefix)
                offset, started = prefix, clock()
            end
            download_opts.on_verifying = function(size)
                verifying = true
                if self._shelf_download_trap ~= trap or self._shelf_sync_cancelled then return end
                local progress = fmtProgress(size, size)
                progress.verifying = true
                self:_updateSyncProgressPct(idx, total, item.title, progress)
            end
            local function pollProgress()
                if verifying or self._shelf_download_trap ~= trap or self._shelf_sync_cancelled then return end
                local bytes = lfs.attributes(stage .. ".tmp.incoming","size") or lfs.attributes(stage .. ".tmp", "size")
                if bytes and bytes > 0 then
                    local progress = fmtProgress(offset + bytes, total_bytes)
                    local elapsed = clock() - started
                    if elapsed > 0 then progress.rate = bytes / elapsed end
                    self:_updateSyncProgressPct(idx, total, item.title, progress)
                end
                UIManager:scheduleIn(0.8, pollProgress)
            end
            UIManager:scheduleIn(0.8, pollProgress)
        end
        self:runAdapterRequest(function(api)
            return self.shelf_sync:downloadItemToFile(item, download_opts, api, stage)
        end, function(ok, err, code, details)
            item.verified_sha=details and details.checksum
            self._shelf_download_trap = nil
            trap.dismiss_callback = nil
            os.remove(stage .. ".tmp")
            if ok == nil or self._shelf_sync_cancelled or (opts.collection and not opts.collection.valid()) then
                os.remove(stage)
                handleCancel()
                return
            end
            if ok then
                if lfs and lfs.attributes(item.dest_path) then
                    ok, err = false, _("A file already exists at the download destination")
                else
                    ok, err = os.rename(stage, item.dest_path)
                end
            end
            if ok then
                ok, err = pcall(self.shelf_sync.recordDownload, self.shelf_sync, item,
                    plan.cleanup.shelf_id, plan.cleanup.sync_start, downloaded_files_to_refresh, downloaded_files_to_refresh_set)
            end
            if ok then
                setFailed(grimmlink_self, result, item.book_id, nil)
                result.synced = result.synced + 1
                if not silent then self:_updateSyncProgressPct(idx, total, item.title, fmtProgress(total_bytes, total_bytes)) end
            else
                os.remove(stage)
                result.failed = result.failed + 1
                grimmlink_self:_recordShelfBookIssue(result, item, err)
                logger.warn("GrimmLink: background shelf download failed:", err)
            end
            UIManager:scheduleIn(0.1, startNextDownload)
        end, trap, false, false, "shelf_download")
    end

    local function downloadWithoutShell(item)
        if use_native then runNativeDownloadForItem(item) else runBlockingDownloadForItem(item, 0.1) end
    end

    -- Helper: finish sync (cleanup + summary + broadcast).
    local function finishSync()
        if not silent then
            grimmlink_self:_closeSyncProgress()
            grimmlink_self:showShelfSyncMessage(_("Cleaning up..."), 2)
        end
        runPendingShelfRemovalDrain(function()
            runCleanupPhaseAsync(function()
                -- Cover extraction recreates the cache row from the file's embedded metadata.
                runPostSyncBookInfoRefresh(function()
                    runPostSyncMetadataIndexUpdate(finalizeSyncState)
                end)
            end, false)
        end)
    end

    -- Helper: handle cancellation.
    handleCancel = function()
        result.cancelled = true
        if active_handle then
            pcall(grimmlink_self.api.cancelAsyncDownload, grimmlink_self.api, active_handle)
            active_handle = nil
        end
        grimmlink_self._shelf_sync_running = false
        grimmlink_self._active_sync_shelf_type = nil
        grimmlink_self._active_sync_download_dir = nil
        if not silent and not suppress_completion_summary then
            grimmlink_self:_showSyncCompletionSummary(summaryResult(result))
        end
        if not opts.collection then grimmlink_self:_broadcastSyncResult(result) end
        if on_complete then
            pcall(on_complete, result)
        end
    end

    startNextDownload = function()
        -- Check cancel.
        if grimmlink_self._shelf_sync_cancelled or (opts.collection and not opts.collection.valid()) then
            handleCancel()
            return
        end

        idx = idx + 1
        if idx > total then
            finishSync()
            return
        end

        local item = queue[idx]
        local enough_space, available_bytes, required_bytes, space_reason = grimmlink_self:checkDiskSpaceForShelfItem(item, item.download_dir or active_download_dir)
        if not enough_space then
            result.skipped = (result.skipped or 0) + 1
            local msg = T(
                _("Skipped %1 (bookId=%2): insufficient storage.\nAvailable: %3 MB\nRequired (with margin): %4 MB"),
                safeToString(item and item.title or _("unknown")),
                safeToString(item and item.book_id or "?"),
                math.floor((tonumber(available_bytes) or 0) / (1024 * 1024)),
                math.floor((tonumber(required_bytes) or 0) / (1024 * 1024))
            )
            logger.warn("GrimmLink: " .. msg)
            grimmlink_self:_recordShelfBookIssue(result, item, msg)
            if not silent then
                grimmlink_self:showShelfSyncMessage(msg, 5)
            end
            UIManager:scheduleIn(0.1, startNextDownload)
            return
        elseif space_reason == "space_unavailable" then
            logger.warn("GrimmLink: storage free-space check unavailable; proceeding with download")
        end
        if not silent then
            grimmlink_self:_showSyncProgress(idx, total, item.title, nil)
        end

        if use_async then
            -- === ASYNC PATH: curl/wget subprocess ===
            UIManager:nextTick(function()
                local ok_start, handle_or_err, start_err = pcall(
                    grimmlink_self.shelf_sync.startAsyncDownload,
                    grimmlink_self.shelf_sync, item)
                if not ok_start or not handle_or_err then
                    local start_reason = handle_or_err
                    if ok_start then
                        start_reason = start_err or handle_or_err
                    end
                    disableAsyncForThisSync(
                        "async_start_failed bookId=" .. tostring(item.book_id)
                            .. ": " .. safeToString(start_reason or ok_start),
                        true
                    )
                    downloadWithoutShell(item)
                    return
                end

                active_handle = handle_or_err

                local function pollDownload()
                    if grimmlink_self._shelf_sync_cancelled then
                        handleCancel()
                        return
                    end

                    local ok_poll, status, bytes, total_bytes, exit_code = pcall(
                        grimmlink_self.api.pollAsyncDownload,
                        grimmlink_self.api, active_handle)

                    if not ok_poll then
                        pcall(grimmlink_self.api.cancelAsyncDownload, grimmlink_self.api, active_handle)
                        active_handle = nil
                        disableAsyncForThisSync("async_poll_failed: " .. safeToString(status), false)
                        downloadWithoutShell(item)
                        return
                    end

                    if status == "running" then
                        if not silent then
                            grimmlink_self:_updateSyncProgressPct(
                                idx, total, item.title, fmtProgress(bytes, total_bytes))
                        end
                        UIManager:scheduleIn(0.8, pollDownload)
                    elseif status == "done" then
                        local recorded, record_error = pcall(grimmlink_self.shelf_sync.recordDownload,
                            grimmlink_self.shelf_sync,
                            item, plan.cleanup.shelf_id, plan.cleanup.sync_start,
                            downloaded_files_to_refresh, downloaded_files_to_refresh_set)
                        if recorded then
                            setFailed(grimmlink_self, result, item.book_id, nil)
                            result.synced = result.synced + 1
                        else
                            result.failed = result.failed + 1
                            grimmlink_self:_recordShelfBookIssue(result, item, record_error)
                        end
                        active_handle = nil
                        if not silent then
                            grimmlink_self:_updateSyncProgressPct(
                                idx, total, item.title, fmtProgress(bytes, total_bytes or bytes))
                        end
                        UIManager:scheduleIn(0.5, startNextDownload)
                    else
                        local err = "Download failed for bookId=" .. tostring(item.book_id)
                        if status == "timeout" then
                            err = "Download timeout for bookId=" .. tostring(item.book_id) .. ". Check network quality or server speed."
                        end
                        if exit_code then
                            if exit_code == 0 then
                                err = "Downloaded file was empty, invalid, or could not be saved."
                            elseif exit_code == 127 then
                                err = "Async download tool missing on device (curl/wget not found)."
                            elseif exit_code == 22 then
                                err = "Download HTTP error; the status code is unavailable."
                            elseif exit_code == 28 then
                                err = "Download timed out while connecting to server."
                            elseif exit_code == 7 then
                                err = "Download failed: connection refused by server."
                            elseif exit_code == 6 then
                                err = "Download failed: DNS lookup failed (check URL/network)."
                            else
                                err = err .. " (exit " .. tostring(exit_code) .. ")"
                            end
                        end
                        if status == "timeout" or exit_code == 127 or exit_code == 126 then
                            active_handle = nil
                            disableAsyncForThisSync(err, exit_code == 127 or exit_code == 126)
                            downloadWithoutShell(item)
                            return
                        end
                        result.failed = result.failed + 1
                        grimmlink_self:_recordShelfBookIssue(result, item, err)
                        logger.warn("GrimmLink:", err)
                        active_handle = nil
                        UIManager:scheduleIn(0.1, startNextDownload)
                    end
                end

                UIManager:scheduleIn(0.8, pollDownload)
            end)
        else
            downloadWithoutShell(item)
        end
    end

    -- Kick off the first download.
    UIManager:scheduleIn(0.2, startNextDownload)

    -- Return nil because results come asynchronously.
    return nil
end

function Grimmlink:normalizeShelfList(shelves)
    local shelf_list = shelves
    if type(shelf_list) == "table" and type(shelf_list.content) == "table" then
        shelf_list = shelf_list.content
    elseif type(shelf_list) == "table" and type(shelf_list.items) == "table" then
        shelf_list = shelf_list.items
    end
    if type(shelf_list) ~= "table" then
        return {}
    end
    local normalized = {}
    for _, shelf in ipairs(shelf_list) do
        if type(shelf) == "table" then
            local shelf_type = normalizeShelfType(shelf.type or shelf.shelfType or shelf.shelf_type)
            local shelf_id = tonumber(shelf.id or shelf.shelfId or shelf.shelf_id)
            normalized[#normalized + 1] = {
                id = shelf_id,
                shelfId = shelf_id,
                name = shelf.name or shelf.title,
                title = shelf.title,
                type = shelf_type,
                shelfType = shelf_type,
                bookCount = shelf.bookCount or shelf.book_count or shelf.totalBooks or shelf.total_books,
                description = shelf.description,
            }
        end
    end
    return normalized
end

function Grimmlink:setShelfListCache(shelf_list)
    if type(shelf_list) ~= "table" then
        self._shelf_list_cache = nil
        self._shelf_list_cache_ts = nil
        return
    end
    self._shelf_list_cache = {}
    for idx, shelf in ipairs(shelf_list) do
        self._shelf_list_cache[idx] = shelf
    end
    self._shelf_list_cache_ts = os.time()
end

function Grimmlink:getCachedShelfList(max_age_seconds)
    local ttl = tonumber(max_age_seconds) or 90
    if ttl <= 0 then
        return nil, nil
    end
    if type(self._shelf_list_cache) ~= "table" or #self._shelf_list_cache == 0 then
        return nil, nil
    end
    if not self._shelf_list_cache_ts then
        return nil, nil
    end
    local age = os.time() - self._shelf_list_cache_ts
    if age < 0 or age > ttl then
        return nil, age
    end
    return self._shelf_list_cache, age
end

function Grimmlink:setShelfBooksCache(shelf_id, shelf_type, books)
    if not shelf_id or type(books) ~= "table" then
        return
    end
    self._shelf_books_cache = self._shelf_books_cache or {}
    local cache_key = normalizeShelfType(shelf_type) .. ":" .. tostring(shelf_id)
    self._shelf_books_cache[cache_key] = {
        ts = os.time(),
        books = books,
    }
end

function Grimmlink:getCachedShelfBooks(shelf_id, shelf_type, max_age_seconds)
    if not shelf_id then
        return nil, nil
    end
    local ttl = tonumber(max_age_seconds) or 15
    if ttl <= 0 then
        return nil, nil
    end
    local cache_map = self._shelf_books_cache
    if type(cache_map) ~= "table" then
        return nil, nil
    end
    local cache_key = normalizeShelfType(shelf_type) .. ":" .. tostring(shelf_id)
    local entry = cache_map[cache_key]
    -- Backward compatibility with very old cache key format (shelf-id only).
    -- IMPORTANT: only allow this fallback when shelf_type was not explicitly provided,
    -- otherwise regular/magic caches can bleed into each other for the same shelf id.
    local shelf_type_raw = shelf_type
    if type(shelf_type_raw) == "string" then
        shelf_type_raw = shelf_type_raw:gsub("^%s+", ""):gsub("%s+$", "")
    end
    if type(entry) ~= "table" and (shelf_type_raw == nil or shelf_type_raw == "") then
        entry = cache_map[tostring(shelf_id)]
    end
    if type(entry) ~= "table" or type(entry.books) ~= "table" or not entry.ts then
        return nil, nil
    end
    local age = os.time() - entry.ts
    if age < 0 or age > ttl then
        return nil, age
    end
    return entry.books, age
end

function Grimmlink:applyShelfSelection(shelf_id, shelf_name, shelf_type)
    local normalized_id = maybeNumber(shelf_id)
    local normalized_type = normalizeShelfType(shelf_type)
    if not normalized_id then
        return false
    end
    local name = safeToString(shelf_name)

    if normalized_type == "magic" then
        self:saveSetting("selected_magic_shelf_id", normalized_id)
        self:saveSetting("selected_magic_shelf_name", name)
        self:saveSetting("sync_magic_shelf_enabled", true)
    else
        self:saveSetting("selected_regular_shelf_id", normalized_id)
        self:saveSetting("selected_regular_shelf_name", name)
        self:saveSetting("sync_regular_shelf_enabled", true)
    end

    self:saveSetting("shelf_id", normalized_id)
    self:saveSetting("shelf_name", name)
    self:saveSetting("shelf_type", normalized_type)
    return true
end

function Grimmlink:showShelfPickerDialog(shelf_list, from_cache, cache_age_seconds, requested_type)
    if type(shelf_list) ~= "table" or #shelf_list == 0 then
        self:showMessage(_("No shelves available"), 3)
        return
    end

    local buttons = {}
    buttons[#buttons + 1] = {
        {
            text = _("Refresh shelf list"),
            callback = function()
                self:invokeSafely("refresh shelf picker", function()
                    if self._shelf_picker_dialog then
                        UIManager:close(self._shelf_picker_dialog)
                        self._shelf_picker_dialog = nil
                    end
                    self:showShelfPicker(true, requested_type)
                end)
            end,
        },
    }

    local grouped = { regular = {}, magic = {} }
    for _, shelf in ipairs(shelf_list) do
        local shelf_type = normalizeShelfType(shelf.type or shelf.shelfType or shelf.shelf_type)
        grouped[shelf_type][#grouped[shelf_type] + 1] = shelf
    end

    local function addHeader(text)
        buttons[#buttons + 1] = {
            {
                text = text,
                callback = function() end,
            },
        }
    end

    local function addShelfButton(shelf)
        local shelf_id = tonumber(shelf.id or shelf.shelfId or shelf.shelf_id)
        local shelf_type = normalizeShelfType(shelf.type or shelf.shelfType or shelf.shelf_type)
        local shelf_name = safeToString(shelf.name or shelf.title)
        if shelf_name == "" then
            shelf_name = shelf_id and ("Shelf #" .. tostring(shelf_id)) or _("Unnamed shelf")
        end
        local count_value = shelf.bookCount or shelf.book_count or shelf.totalBooks or shelf.total_books
        local count_str = count_value and (" (" .. tostring(count_value) .. ")") or ""
        local type_label = shelf_type == "magic" and _("[Magic] ") or _("[Regular] ")
        buttons[#buttons + 1] = {
            {
                text = type_label .. shelf_name .. count_str,
                callback = function()
                    self:invokeSafely("select shelf", function()
                        if not shelf_id then
                            self:showMessage(_("Invalid shelf ID from server"), 4)
                            return
                        end
                        self:applyShelfSelection(shelf_id, shelf_name, shelf_type)
                        if self._shelf_picker_dialog then
                            UIManager:close(self._shelf_picker_dialog)
                            self._shelf_picker_dialog = nil
                        end
                        self:showMessage(T(_("Shelf selected: %1"), shelf_name), 2)
                    end)
                end,
            },
        }
    end

    if #grouped.regular > 0 then
        addHeader(_("Regular Shelves"))
        for _, shelf in ipairs(grouped.regular) do
            addShelfButton(shelf)
        end
    end
    if #grouped.magic > 0 then
        addHeader(_("Magic Shelves"))
        for _, shelf in ipairs(grouped.magic) do
            addShelfButton(shelf)
        end
    end

    buttons[#buttons + 1] = {
        {
            text = _("Cancel"),
            callback = function()
                self:invokeSafely("cancel shelf picker", function()
                    if self._shelf_picker_dialog then
                        UIManager:close(self._shelf_picker_dialog)
                        self._shelf_picker_dialog = nil
                    end
                end)
            end,
        },
    }

    local title = _("Select Shelf to Sync")
    if requested_type == "magic" then
        title = _("Select Magic Shelf to Sync")
    elseif requested_type == "regular" then
        title = _("Select Regular Shelf to Sync")
    end
    if from_cache then
        local age_value = tostring(math.max(0, math.floor(tonumber(cache_age_seconds) or 0)))
        title = T(_("%1 (cached %2s)"), title, age_value)
    end

    self._shelf_picker_dialog = ButtonDialog:new{
        title = title,
        buttons = buttons,
    }
    UIManager:show(self._shelf_picker_dialog)
end

function Grimmlink:showShelfPicker(force_refresh, requested_type)
    if not self:requireReady({ require_api = true }) then
        return
    end
    if not self.enabled then
        self:showMessage(_("GrimmLink sync is disabled. Enable it first."), 3)
        return
    end
    if self.server_url == "" or self.username == "" then
        self:showMessage(_("Configure server URL and username first."), 3)
        return
    end
    if not force_refresh then
        local cached_list, cache_age = self:getCachedShelfList(90)
        if cached_list then
            self:showShelfPickerDialog(cached_list, true, cache_age, requested_type)
            return
        end
    end

    if not self:isOnline() then
        self:showMessage(_("No network connection"), 3)
        return
    end
    if not self:refreshApiClient() then
        self:showMessage(_("Connection not ready"), 3)
        return
    end

    self:showMessage(_("Fetching shelves from server..."), 2)
    self:runAdapterRequest(function(api)
        return api:getShelves(requested_type)
    end, function(ok, shelves)
        if ok == nil then return end
        if not ok then
            local cached_list, cache_age = self:getCachedShelfList(300)
            if cached_list then
                self:showMessage(_("Using cached shelf list (server not reachable)"), 3)
                self:showShelfPickerDialog(cached_list, true, cache_age, requested_type)
                return
            end
            self:showMessage(T(_("Failed to fetch shelves: %1"), safeToString(shelves)), 4)
            return
        end

        local shelf_list = self:normalizeShelfList(shelves)
        if type(shelf_list) ~= "table" or #shelf_list == 0 then
            self:showMessage(_("No shelves available"), 3)
            return
        end

        self:setShelfListCache(shelf_list)
        self:showShelfPickerDialog(shelf_list, false, nil, requested_type)
    end, nil, false, false, "shelf_list")
end

function Grimmlink:showShelfTypeChooser(title, on_select)
    local dialog
    local function choose(type_value)
        if dialog then
            UIManager:close(dialog)
        end
        if type(on_select) == "function" then
            on_select(type_value)
        end
    end
    dialog = ButtonDialog:new{
        title = title or _("Select Shelf Type"),
        buttons = {
            {
                {
                    text = _("regular"),
                    callback = function() choose("regular") end,
                },
                {
                    text = _("magic"),
                    callback = function() choose("magic") end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    callback = function() choose(nil) end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function Grimmlink:validateShelfIdAndMaybeSave(shelf_id, shelf_type, save_on_success)
    local normalized_id = maybeNumber(shelf_id)
    local normalized_type = normalizeShelfType(shelf_type)
    if not normalized_id then
        self:showMessage(_("Invalid shelf ID"), 3)
        return
    end
    if not self:requireReady({ require_api = true }) then
        return
    end
    if not self:isOnline() then
        self:showMessage(_("No network connection"), 3)
        return
    end
    if not self:refreshApiClient() then
        self:showMessage(_("Connection not ready"), 3)
        return
    end

    self:showMessage(_("Validating shelf access..."), 2)
    self:runAdapterRequest(function(api)
        local ok, books, code = api:getShelfBooks(normalized_id, normalized_type)
        if not ok then return false, books, code end
        local ok_shelves, shelves = api:getShelves(normalized_type)
        local shelf_name = nil
        if ok_shelves and type(shelves) == "table" then
            for _, shelf in ipairs(shelves) do
                if maybeNumber(shelf.id or shelf.shelfId or shelf.shelf_id) == normalized_id then
                    shelf_name = safeToString(shelf.name or shelf.title)
                    break
                end
            end
        end
        return true, { name = shelf_name, count = #books }
    end, function(ok_books, response, code)
        if ok_books == nil then return end
        if not ok_books then
            local numeric_code = tonumber(code)
            if numeric_code == 403 then
                self:showMessage(_("Shelf exists but is not accessible to this KOReader user"), 4)
            elseif numeric_code == 404 then
                self:showMessage(_("Shelf not found for this type or user"), 4)
            else
                self:showMessage(T(_("Shelf validation failed: %1"), safeToString(response)), 4)
            end
            return
        end
        local shelf_name = response.name
        if not shelf_name or shelf_name == "" then
            shelf_name = T(_("Shelf #%1"), normalized_id)
        end

        if save_on_success then
            self:applyShelfSelection(normalized_id, shelf_name, normalized_type)
            self:showMessage(T(_("Shelf saved: %1 (%2)"), shelf_name, normalized_type), 3)
        else
            self:showMessage(T(_("Shelf is accessible: %1 (%2)\nBooks visible: %3"), shelf_name, normalized_type, response.count), 4)
        end
    end)
end

function Grimmlink:promptAndValidateShelfId(save_on_success)
    local verb = save_on_success and _("Add Shelf by ID") or _("Validate Shelf ID")
    self:showShelfTypeChooser(verb, function(chosen_type)
        if not chosen_type then
            return
        end
        self:showNumberInput(_("Shelf ID"), self.shelf_id or 0, _("Enter shelf id"), function(value)
            local shelf_id = maybeNumber(value)
            if not shelf_id then
                self:showMessage(_("Invalid shelf ID"), 3)
                return
            end
            self:validateShelfIdAndMaybeSave(shelf_id, chosen_type, save_on_success == true)
        end)
    end)
end

end

return M
