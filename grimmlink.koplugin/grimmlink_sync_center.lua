-- Local sync status and per-file history. No network calls when opening the center.
local M = {}

function M.install(Grimmlink, deps)
    local UI, Dialog = deps.UIManager, deps.ButtonDialog
    local _, T = deps._, deps.T
    local function key(plugin, suffix)
        return "reader_" .. deps.stableTextHash(table.concat({
            plugin.server_url or "", plugin.remote_url or "", plugin.username or "", suffix,
        }, "\n"), true)
    end
    local function read(plugin, suffix)
        local db = plugin.db
        local value = db and db.getPluginSetting and db:getPluginSetting(key(plugin, suffix))
        return type(value) == "table" and value or {}
    end
    local function save(plugin, suffix, value)
        local db = plugin.db
        return db and db.savePluginSetting and db:savePluginSetting(key(plugin, suffix), value)
    end
    local function dialog(title, rows, center)
        local widget
        local pressed = false
        local buttons = {}
        for i, row in ipairs(rows) do
            buttons[i] = {}
            for j, action in ipairs(row) do
                local callback = action[2]
                buttons[i][j] = { text = action[1], callback = function()
                    if center and pressed then return end
                    pressed = center
                    UI:close(widget)
                    if not callback then return end
                    if not center or action[3] then return callback() end
                    local feedback = deps.InfoMessage:new{ text = action[1] .. "…" }
                    UI:show(feedback)
                    if UI.forceRePaint then UI:forceRePaint() end
                    UI:scheduleIn(0.3, function()
                        UI:close(feedback)
                        callback()
                    end)
                end }
            end
        end
        widget = Dialog:new{ title=title, buttons=buttons }
        UI:show(widget)
        return widget
    end

    require("grimmlink_library").install(Grimmlink,deps,dialog)
    if deps.ContinueReading then
        deps.ContinueReading.install(Grimmlink, deps, key, dialog)
    end

    function Grimmlink:rememberQueueResult(summary)
        local done = (summary.progress_synced or 0) + (summary.sessions_synced or 0) + (summary.metadata_synced or 0)
        local failures = (summary.progress_failed or 0) + (summary.sessions_failed or 0) + (summary.metadata_failed or 0)
        local accepted = summary.adapter_queued or 0
        local errors = #(summary.step_errors or {})
        if done + failures + accepted + errors + (summary.progress_paused or 0) > 0 then
            save(self, "queue", {at=deps.nowUtc(), done=done, failed=failures, accepted=accepted, errors=errors})
        end
    end

    function Grimmlink:rememberShelfResult(result)
        local errors,issues={},{}
        for i,msg in ipairs(result.errors or {}) do
            errors[i]=msg
            issues[i]=(result.book_issues or {})[i] or false
        end
        save(self, "shelf", {errors=errors,book_issues=issues,at=deps.nowUtc(), done=result.synced or 0,
            issues=math.max(result.failed or 0, #(result.errors or {})), cancelled=result.cancelled == true})
    end

    function Grimmlink:showSyncCenter()
        if not self.db then self:showMessage(_("Database not available"), 3) return end
        local q = self:getQueueSummaryCounters()
        local paused = self.db.isProgressPaused and self.db:getPendingProgressCount(true) or 0
        local failures = self:failedDownloadCount()
        local queue, shelf = read(self, "queue"), read(self, "shelf")
        local paired = self:activePair()
        local checked = self.api and self.api.route_result
        local route = paired and _("not tested") or self.active_url_source or _("not tested")
        if checked then
            route = checked.source == "local" and _("LAN") or _("Remote")
            if checked.ms then route = route .. " · " .. checked.ms .. " ms" end
        end
        local text = {
            _("GrimmLink · Sync Center"),
            self:isOnline() and T(_("Network available · Route: %1"), route) or _("Offline"),
            T(_("Pending: %1 positions · %2 sessions · %3 metadata"), q.pending_progress or 0,
                q.pending_sessions or 0, q.pending_metadata or 0),
        }
        if paused > 0 then
            text[#text + 1] = T(_("Awaiting review: %1 · Open the book → Sync Reading Progress"), paused)
        end
        if (q.pending_shelf_removals or 0) > 0 then
            text[#text + 1] = T(_("Shelf removals: %1"), q.pending_shelf_removals)
        end
        if failures > 0 then
            text[#text + 1] = T(_("Failed downloads on selected shelf: %1"), failures)
        end
        -- A route is invalidated on network or profile changes. Never reuse
        -- a previous device's counters after that point.
        local last = checked and checked.status
        if paired and last then
            local uploads = last.uploads or {}
            text[#text + 1] = T(_("Last check · Grimmory %1 · %2 queued on Adapter"),
                (last.upstream or {}).state or "?", uploads.pending or 0)
            if (uploads.conflict or 0) > 0 or (uploads.failed or 0) > 0 then
                text[#text + 1] = T(_("Adapter conflicts: %1 · Failed: %2"), uploads.conflict or 0, uploads.failed or 0)
            end
        end
        if queue.at then
            local line = T(_("Queue %1 · %2 synced · %3 failed"), deps.formatTimestamp(queue.at), queue.done, queue.failed)
            if (queue.accepted or 0) > 0 then line = line .. T(_(" · %1 sent to Adapter"), queue.accepted) end
            if (queue.errors or 0) > 0 then line = line .. T(_(" · %1 queue errors"), queue.errors) end
            text[#text + 1] = line
        end
        if shelf.at then
            text[#text+1] = shelf.cancelled and _("Last shelf sync cancelled") or
                T(_("Shelf %1 · %2 downloaded · %3 issues"), deps.formatTimestamp(shelf.at), shelf.done, shelf.issues)
        end
        local rows = {}
        if not self.enabled then
            text[#text + 1] = _("Enable GrimmLink in Settings → Advanced.")
        elseif not self:isConnectionConfigured() then
            rows[1] = {{_("Connect to GrimmLink"), function() self:showConnectChoices() end, true}}
        else
            local count = #self:getShelfSelections()
            local canSyncShelves = self.shelf_sync_enabled and count > 0
            if canSyncShelves then
                rows[1] = {{_("Sync All"), function() self:startPendingSync({include_shelves = true}) end, true}}
            end
            rows[#rows + 1] = {
                {_("Sync Pending"), function() self:startPendingSync() end, true},
                {_("Test Connection"), function() self:testConnection(true) end},
            }
            local shelves = {{T(_("My Shelves (%1)"), count), function() self:showMyShelves() end}}
            if canSyncShelves then
                shelves[2] = {_("Preview Changes"), function() self:previewShelf() end}
            end
            rows[#rows + 1] = shelves
            local issues = {}
            if canSyncShelves and failures > 0 then
                issues[1] = {_("Retry Failed Downloads"), function() self:retryFailedDownloads() end}
            end
            if shelf.errors and #shelf.errors > 0 then
                issues[#issues + 1] = {_("View Issues"), function() self:_showShelfSyncIssues(shelf, 1) end, true}
            end
            if #issues > 0 then rows[#rows + 1] = issues end
            if paired and (self._edition_count or 0) > 0 then
                rows[#rows + 1] = {{T(_("Review %1 book updates"), self._edition_count),
                    function() self:showBookUpdates() end, true}}
            end
            if self.current_session then
                rows[#rows + 1] = {{_("Continue Reading"), function() self:showContinueReading() end}}
            end
        end
        rows[#rows + 1] = {{_("Refresh"), function() self:showSyncCenter() end, true}, {_("Close")}}
        return dialog(table.concat(text, "\n"), rows, true)
    end

    local function locator(point)
        return point.location or point.progress or point.currentPage
    end
    function Grimmlink:saveReadingPoint(hash, point)
        if not hash or not point or not locator(point) or locator(point) == "" then return false end
        if self:isReflowableFormat(point.file_path, point.bookType, point.fileFormat)
            and tonumber(locator(point)) then return false end
        if not self:isTrackingEnabled(hash, point.file_path) then return false end
        local suffix = "history/" .. hash
        local history = read(self, suffix)
        if history[1] and tostring(locator(history[1])) == tostring(locator(point)) then return true end
        local entry = { timestamp=point.timestamp or deps.nowUtc(), fileFormat=point.fileFormat or point.bookType,
            currentPage=point.currentPage, totalPages=point.totalPages, location=point.location,
            progress=point.progress, percentage=point.percentage, device=point.device or self.device_name }
        table.insert(history, 1, entry)
        while #history > 25 do table.remove(history) end
        return save(self, suffix, history)
    end

    function Grimmlink:showProgressHistory()
        local session = self.current_session
        local hash = session and session.file_hash
        if not hash or not self.ui or not self.ui.document then
            self:showMessage(_("Open a book to review its history."), 3)
            return
        end
        if not self:isTrackingEnabled(hash, session.file_path) then self:showTrackingDisabledMessage() return end
        local scope = key(self, "history/" .. hash)
        local document = self.ui and self.ui.document
        local path = session.file_path
        local function active()
            return session == self.current_session and hash == session.file_hash and self.ui and self.ui.document == document
                and path == session.file_path and (not document.file or document.file == path)
                and key(self, "history/" .. hash) == scope and self:isTrackingEnabled(hash, session.file_path)
        end
        local function restore(point)
            if not active() then return end
            if point.fileFormat and self:isFixedPageFormat(path) ~= self:isFixedPageFormat(path, nil, point.fileFormat) then
                self:showMessage(_("This position is incompatible with the open book."), 4)
                return
            end
            local current = self:getCurrentProgressSnapshot(hash, session.file_path, session.book_id, session.book_file_id)
            if not self:saveReadingPoint(hash, current) then
                self:showMessage(_("Could not save the current position. Restore cancelled."), 4)
                return
            end
            local target = {}
            for k,v in pairs(point) do target[k]=v end
            target.file_path, target.bookHash, target.timestamp = session.file_path, hash, deps.nowUtc()
            target.device, target.deviceId = self.device_name, self.device_id
            if not self:applyRemoteProgress(target) then self:showMessage(_("Could not restore this position."), 4) return end
            self:rememberLocalSnapshot(hash, target, "history-restore")
            self:showMessage(_("Position restored. Normal sync settings still apply."), 4)
        end
        local function showPage(items, page, server)
            if not active() then return end
            local rows = {}
            local pages = math.max(1, math.ceil(#items / 4))
            for i=(page-1)*4+1, math.min(page*4,#items) do
                local point = items[i]
                local stamp = deps.formatTimestamp(point.timestamp)
                local label = point.currentPage and T(_("Page %1"),point.currentPage)
                    or (point.percentage and point.percentage > 0 and string.format("%.1f%%",point.percentage))
                    or _("EPUB location")
                rows[#rows+1] = {{label .. " · " .. stamp, function()
                    if not active() then return end
                    dialog(table.concat({_("Return to this position?"), label, stamp, point.device or "",
                        _("The current position is saved first. Auto-push may sync the restored position on close.")}, "\n"), {
                        {{_("Restore"), function() UI:nextTick(function() restore(point) end) end},
                         {_("Cancel"), function() showPage(items,page,server) end}},
                    })
                end}}
            end
            if pages > 1 then
                local nav = {}
                if page>1 then nav[#nav+1]={_("Previous"), function() showPage(items,page-1,server) end} end
                if page<pages then nav[#nav+1]={_("Next"), function() showPage(items,page+1,server) end} end
                rows[#rows+1]=nav
            end
            if server then
                rows[#rows+1]={{_("On this device"), function() self:showProgressHistory() end}}
            elseif (self:adapterFeatures() or {}).progressHistoryV1 ~= false then
                rows[#rows+1]={{_("Load Adapter History"), function()
                    if not active() then return end
                    if not self:isOnline() or not self:refreshApiClient() then self:showMessage(_("Offline"), 2) return end
                    self:runAdapterRequest(function(api) return api:getProgressHistory(hash) end,
                        function(ok, records, code)
                            if not active() then return end
                            if not ok then
                                self:showMessage(code == 404 and _("Adapter history requires Adapter 0.3 or later.")
                                    or _("Could not load Adapter history."), 4)
                                return
                            end
                            showPage(records, 1, true)
                        end, nil, false, true, "progress_history")
                end}}
            end
            rows[#rows+1]={{_("Close")}}
            local title = server and _("Adapter history") or _("History on this device")
            return dialog(title .. " · " .. page .. "/" .. pages .. (#items==0 and "\n" .. _("No saved positions yet.") or ""), rows)
        end
        return showPage(read(self, "history/" .. hash), 1, false)
    end
end

return M
