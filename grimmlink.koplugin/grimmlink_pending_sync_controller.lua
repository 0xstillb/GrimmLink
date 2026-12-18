local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local UIManager = deps.UIManager
    local _ = deps._
    local T = deps.T
    local DEFAULTS = deps.DEFAULTS
    local nowUtc = deps.nowUtc
    local safeDbValueCall = deps.safeDbValueCall

local function hasQueueBacklog(counters)
    counters = type(counters) == "table" and counters or {}
    return (tonumber(counters.pending_progress) or 0) > 0
        or (tonumber(counters.pending_sessions) or 0) > 0
        or (tonumber(counters.pending_metadata) or 0) > 0
end

local function cloneTable(input)
    local copy = {}
    for key, value in pairs(input or {}) do
        copy[key] = value
    end
    return copy
end

function Grimmlink:syncPendingNow(silent, opts)
    if self._pending_job and (not opts or opts.job ~= self._pending_job) then
        if not silent then self:showMessage(_("Sync already in progress"), 2) end
        return
    end
    if not silent and not (opts and opts.job) and self:canRunAdapterTask() and self.pending_sync then
        return self:startPendingSync(opts)
    end
    if self.pending_sync and type(self.pending_sync.syncPendingNow) == "function" then
        local summary = self.pending_sync:syncPendingNow(self, silent, opts)
        if summary and self.rememberQueueResult then self:rememberQueueResult(summary) end
        return summary
    end

    opts = opts or {}

    if not silent then
        local context = self:getCurrentDocumentContext()
        if context and not self:isTrackingEnabledForContext(context) then
            self:showTrackingDisabledMessage()
        else
            self:extractAndQueueCurrentMetadata("manual-sync")
        end
        if not self:isOnline() then
            self:maybePromptEnableWifiForManualSync()
            return
        end
    end

    if not self:requireReady({ require_api = true, silent = silent }) then
        return
    end

    local api = opts.job and opts.job.api
    local progress_synced, progress_failed = self:syncPendingProgress(true, opts.progress_limit, not silent, api)
    local sessions_synced, sessions_failed = self:syncPendingSessions(true, opts.session_limit, nil, api)
    local metadata_synced, metadata_failed = self:syncPendingMetadata(true, opts.metadata_limit, not silent, api)

    if not silent then
        self:showMessage(T(
            _("GrimmLink sync complete\nProgress: %1 synced, %2 failed\nSessions: %3 synced, %4 failed\nMetadata: %5 synced, %6 failed"),
            progress_synced,
            progress_failed,
            sessions_synced,
            sessions_failed,
            metadata_synced,
            metadata_failed
        ), 4)
    end
end

-- Keep the database, receipt handling and queue decisions on the UI thread.
-- Yield only the HTTP request, then resume with the normal APIClient return values.
function Grimmlink:startPendingSync(options)
    local opts = cloneTable(options)
    local all = opts.include_shelves
    if self._pending_job or self:_isShelfSyncRunning() then
        self:showMessage(_("Sync already in progress"), 2)
        return
    end
    if not self:requireReady({require_api=true}) then return end
    if not self:isOnline() then return self:maybePromptEnableWifiForManualSync() end
    local api, db, session = self.api, self.db, self.current_session
    local server, remote, user, password, grant = self.server_url, self.remote_url, self.username, self.password, self.reader_grant
    local job = { api = setmetatable({manual_retries={}}, {__index=api}) }
    self._pending_job, opts.job = job, job
    local title = opts.metadata_only and _("Metadata Sync") or all and _("Sync All · 1/2") or _("Sync Pending")
    local labels = {
        syncPendingProgress = _("Reading positions"),
        syncPendingSessions = _("Reading sessions"),
        syncPendingMetadata = _("Notes, bookmarks and ratings"),
    }
    local function close()
        if job.widget then
            UIManager:close(job.widget)
            job.widget = nil
        end
    end
    local function finish(message)
        if self._pending_job ~= job then return end
        self._pending_job = nil
        close()
        if message then self:showMessage(message, 4) end
    end
    job.dispose = function() finish() end
    local function current()
        if self._pending_job ~= job then return false end
        if self.current_session ~= session then finish() return false end
        if self.api ~= api or self.db ~= db or self.server_url ~= server or self.remote_url ~= remote
            or self.username ~= user or self.password ~= password or self.reader_grant ~= grant then
            finish(_("Sync stopped. Connection settings changed."))
            return false
        end
        return true
    end
    local function paint(label)
        if label == job.label then return end
        job.label = label
        close()
        job.widget = deps.ButtonDialog:new{
            title = title .. "\n" .. label,
            buttons = {{{text = _("Stop sync"), callback = function()
                job.stop = true
                close()
                self:showMessage(_("Stopping after the current request…"), 2)
            end}}},
        }
        UIManager:show(job.widget)
        if UIManager.forceRePaint then UIManager:forceRePaint() end
    end
    function job.api:request(method, path, body, headers, timeout)
        return coroutine.yield(function(worker)
            local ok, code, data = worker:request(method, path, body, headers, timeout)
            return ok, data, code
        end)
    end
    local thread = coroutine.create(function()
        if not opts.metadata_only then return self:syncPendingNow(false, opts) end
        job.stage = "syncPendingMetadata"
        local synced, failed = 0, 0
        for attempt = 1, 5 do
            self._adapter_accepted = 0
            local done, errors = self:syncPendingMetadata(true, opts.metadata_limit, true, job.api)
            synced, failed = synced + done, failed + errors
            if failed > 0 or self._adapter_accepted == 0 or attempt == 5 then break end
            coroutine.yield("wait_for_metadata")
        end
        return T(_("Metadata sync result\nSynced: %1\nQueued on Adapter: %2\nFailed: %3\nPending: %4"),
            synced, self._adapter_accepted, failed + (opts.queue_failed or 0),
            safeDbValueCall(self.db, "getPendingMetadataCount", 0))
    end)
    local function step(...)
        if not current() then return end
        local ok, result = coroutine.resume(thread, ...)
        if not ok then return finish(_("Sync interrupted. Check the pending queue.")) end
        if job.stop then return finish() end
        if coroutine.status(thread) == "dead" then
            if opts.metadata_only then return finish(result) end
            if not result or not all then return finish() end
            if #(result.step_errors or {}) > 0 then return finish(_("Queue error. Shelf sync skipped.")) end
            if not self:isOnline() then return finish(_("Offline. Shelf sync skipped.")) end
            local failed = (result.progress_failed or 0) + (result.sessions_failed or 0) + (result.metadata_failed or 0)
            local summary = T(_("Queue: %1 synced · %2 waiting · %3 failed"),
                (result.progress_synced or 0) + (result.sessions_synced or 0) + (result.metadata_synced or 0),
                result.adapter_queued or 0, failed)
            if (result.progress_paused or 0) > 0 then
                summary = summary .. T(_("\nAwaiting review: %1"), result.progress_paused)
            end
            UIManager:scheduleIn(job.label == _("Checking pending items…") and 0.3 or 0.01, function()
                if not current() then return end
                finish()
                if not job.stop then self:syncShelfNow(false, {queue_summary=summary}) end
            end)
            return
        end
        if result == "wait_for_metadata" then
            paint(_("Waiting for Adapter confirmation…"))
            UIManager:scheduleIn(2, function()
                if not current() then return end
                if job.stop then return finish() end
                step()
            end)
            return
        end
        if type(result) ~= "function" or not self:canRunAdapterTask() then
            return finish(_("Background sync unavailable. Pending items kept."))
        end
        paint(labels[job.stage] or _("Connecting…"))
        self:runAfterUiSettles(function()
            if not current() then return end
            if job.stop then return finish() end
            local launched = pcall(self.runAdapterRequest, self, result, function(success, data, code)
                if not current() then return end
                if success == nil then return finish(_("Sync interrupted. Pending items kept.")) end
                step(success, code, data)
            end, nil, false, false, "pending_sync")
            if not launched then finish(_("Could not start background sync.")) end
        end)
    end
    paint(_("Checking pending items…"))
    self:runAfterUiSettles(function()
        if job.stop then return finish() end
        step()
    end)
end

function Grimmlink:getQueueSummaryCounters()
    if self.pending_sync and type(self.pending_sync.getQueueSummaryCounters) == "function" then
        return self.pending_sync:getQueueSummaryCounters(self)
    end
    return {
        pending_progress = safeDbValueCall(self.db, "getPendingProgressCount", 0),
        pending_sessions = safeDbValueCall(self.db, "getPendingSessionCount", 0),
        pending_metadata = safeDbValueCall(self.db, "getPendingMetadataCount", 0),
        pending_shelf_removals = safeDbValueCall(self.db, "getPendingShelfRemovalCount", 0),
    }
end

function Grimmlink:shouldRunAutoPendingSync(cooldown_seconds)
    local cooldown = tonumber(cooldown_seconds) or tonumber(self.auto_sync_cooldown_seconds) or DEFAULTS.auto_sync_cooldown_seconds
    if cooldown <= 0 then
        return true
    end

    local now = nowUtc()
    if self._last_auto_pending_sync_at and (now - self._last_auto_pending_sync_at) < cooldown then
        self:logDbg("GrimmLink: skipping auto pending sync; cooldown active")
        return false
    end
    self._last_auto_pending_sync_at = now
    return true
end

function Grimmlink:schedulePendingSync(label, delay_seconds, opts)
    if self._scheduled_pending_sync then
        return
    end
    opts = opts or {}
    if opts.respect_cooldown and not self:shouldRunAutoPendingSync(opts.cooldown_seconds) then
        return
    end

    local function runPendingSync()
        self._scheduled_pending_sync = nil
        if not self:isOnline() then
            return
        end
        local summary = nil
        self:invokeSafely(label or "pending sync", function()
            summary = self:syncPendingNow(true, opts)
        end, {}, { silent = true })

        local followup_rounds_left = math.max(0, math.floor(tonumber(
            opts._followup_rounds_left or opts.followup_rounds or 0
        ) or 0))
        local processed_total = type(summary) == "table" and (tonumber(summary.processed_total) or 0) or 0
        local queue_remaining = type(summary) == "table" and summary.queue_remaining or self:getQueueSummaryCounters()
        if followup_rounds_left > 0
            and processed_total > 0
            and hasQueueBacklog(queue_remaining)
            and self:isOnline() then
            local next_opts = cloneTable(opts)
            next_opts._followup_rounds_left = followup_rounds_left - 1
            next_opts.respect_cooldown = false
            self:schedulePendingSync(
                label or "pending sync follow-up",
                tonumber(opts.followup_delay_seconds) or 1.0,
                next_opts
            )
        end
    end

    if UIManager and type(UIManager.scheduleIn) == "function" then
        self._scheduled_pending_sync = runPendingSync
        UIManager:scheduleIn(delay_seconds or 0.75, runPendingSync)
    else
        runPendingSync()
    end
end

end

return M
