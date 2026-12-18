local _ = require("gettext")
local M = {}

function M.new()
    local o = {}
    setmetatable(o, { __index = M })
    return o
end

function M:syncThisBookFromPath(plugin, file_path)
    local session = plugin.current_session
    if not session or not file_path or session.file_path ~= file_path then
        plugin:showMessage(_("Open the book to sync progress"), 3)
        return
    end
    if not session.file_hash or session.file_hash == "" then
        plugin:showMessage(_("Could not calculate book hash"), 3)
        return
    end
    if not plugin:isTrackingEnabled(session.file_hash, file_path) then
        return plugin:showTrackingDisabledMessage()
    end
    if plugin._pending_job or (plugin._isShelfSyncRunning and plugin:_isShelfSyncRunning()) then
        return plugin:showMessage(_("Sync already in progress"), 2)
    end
    if plugin:isProgressPaused(session.file_hash) then return plugin:manualPullProgress() end
    local snapshot = plugin:getCurrentProgressSnapshot(session.file_hash, file_path, session.book_id, session.book_file_id)
    -- With a queue, the worker is the sole sender. A direct PUT followed by
    -- a pending sync could immediately send the same 202 receipt twice.
    if plugin.offline_queue_enabled then
        if not plugin:queueProgressSnapshot(snapshot) then
            return plugin:showMessage(_("Could not save this reading position."), 4)
        end
        if not plugin:isOnline() then
            return plugin:showMessage(_("Saved progress to offline queue"), 3)
        end
    elseif plugin:pushProgressSnapshot(snapshot, "manual", false) == false then
        return
    end
    return plugin:syncPendingNow(false)
end
function M:pullRemoteProgressFromPath(plugin, file_path)
    if not plugin.current_session or plugin.current_session.file_path ~= file_path then
        plugin:showMessage(_("Open the book first to pull progress"), 3)
        return
    end
    if not plugin:isTrackingEnabled(plugin.current_session.file_hash, plugin.current_session.file_path) then
        plugin:showTrackingDisabledMessage()
        return
    end
    plugin:manualPullProgress()
end

function M:buildProgressPayload(snapshot, reason)
    if type(snapshot) ~= "table" then
        return nil
    end
    return {
        bookHash = snapshot.bookHash,
        bookId = snapshot.bookId,
        bookFileId = snapshot.bookFileId,
        progress = snapshot.progress,
        location = snapshot.location,
        percentage = snapshot.percentage,
        currentPage = snapshot.currentPage,
        totalPages = snapshot.totalPages,
        timestamp = snapshot.timestamp,
        fileFormat = snapshot.fileFormat,
        reason = reason or "manual",
    }
end

return M
