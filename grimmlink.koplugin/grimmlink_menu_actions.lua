local _ = require("gettext")
local ok_ffiutil, ffiutil = pcall(require, "ffi/util")
local function fallbackTemplate(text, ...)
    local args = { ... }
    return (tostring(text or ""):gsub("%%(%d+)", function(index)
        local value = args[tonumber(index)]
        return value == nil and "" or tostring(value)
    end))
end
local T = ok_ffiutil and ffiutil and ffiutil.template or fallbackTemplate
local M = {}

function M.new()
    local o = {}
    setmetatable(o, { __index = M })
    return o
end

function M:buildFileManagerActionItems(plugin, path_resolver)
    local resolve = path_resolver
    local function filePath()
        if type(resolve) == "function" then
            local ok, value = pcall(resolve)
            if ok and value and value ~= "" then
                return tostring(value)
            end
        end
        return nil
    end

    local function requireFilePath()
        local file_path = filePath()
        if file_path then
            return file_path
        end
        plugin:showMessage(_("Long-press on a book file first"), 3)
        return nil
    end

    local actions = {
        { text = _("Toggle Tracking"), method = "toggleTrackingByPath" },
        { text = _("Match Book"), method = "matchBookByPath" },
        { text = _("Show Debug Info"), method = "showBookDebugInfoByPath" },
    }

    local items = {}
    for i, action in ipairs(actions) do
        items[i] = {
            text = T(_("GrimmLink: %1"), action.text),
            short_text = action.text,
            callback = function()
                local file_path = requireFilePath()
                if not file_path then
                    return
                end
                local fn = plugin and plugin[action.method]
                if type(fn) == "function" then
                    fn(plugin, file_path)
                else
                    plugin:showMessage(_("Book action unavailable"), 3)
                end
            end,
        }
    end
    return items
end

function M:isReaderBookContext(plugin)
    local session = plugin and plugin.current_session
    -- Matching is asynchronous. Progress and history can use a hash before
    -- the Adapter has returned a book ID.
    return session ~= nil and session.file_path ~= nil
        and (session.book_id ~= nil or (session.file_hash ~= nil and session.file_hash ~= ""))
end

function M:buildBookItem(plugin)
    local function metadataEnabled()
        return plugin.metadata_sync_enabled and (plugin:adapterFeatures() or {}).metadataApiSync ~= false
    end
    local notes = {
        { text = _("Preview Metadata"), callback = function() plugin:showMetadataPreview() end },
        { text = _("Pull Web Bookmarks"), enabled_func = metadataEnabled,
            callback = function() plugin:pullRemoteMetadataNow(false, 100, "bookmark") end },
        { text = _("Pull Remote Metadata"), enabled_func = metadataEnabled,
            callback = function() plugin:pullRemoteMetadataForCurrentBook(false, 100) end },
        { text = _("Sync Metadata Now"), enabled_func = metadataEnabled,
            callback = function() plugin:syncMetadataNow() end },
        { text = _("Repair Metadata"), enabled_func = metadataEnabled, sub_item_table = {
            { text = _("Rebuild Metadata Queue"), callback = function() plugin:rebuildMetadataQueueForCurrentBook() end },
            { text = _("Force Re-upload"), callback = function() plugin:forceMetadataResyncForCurrentBook() end },
            { text = _("Reset Pull Cursor"), callback = function() plugin:resetMetadataPullCursorForCurrentBook() end },
        } },
    }
    return {
        id = "this_book", text = _("This Book"), sub_item_table = {
            { text = _("Send Current Progress"), callback = function()
                local session = plugin.current_session
                if not session then return plugin:showMessage(_("No book currently open"), 3) end
                plugin:syncThisBookFromPath(session.file_path)
            end },
            { id = "progress_history", text = _("Progress History"), callback = function() plugin:showProgressHistory() end },
            { text = _("Reading Completion"), callback = function() plugin:showReadingCompletionMenu() end },
            { text = _("Reading Status"), callback = function() plugin:showManualReadStatusMenu() end },
            { id = "notes", text = _("Notes & Bookmarks"), sub_item_table = notes },
            { text = _("Re-match Current Book"), callback = function() plugin:rematchCurrentBook() end },
        },
    }
end

function M:buildStatusItems(plugin, load_errors)
    local items = {
        { text = _("Show About"), callback = function() plugin:showAbout() end },
        { text = _("Database Status"), callback = function() plugin:showDatabaseStatus() end },
        { text = _("Export GrimmLink Debug Info"), callback = function() plugin:exportDebugInfo() end },
        { text = _("Export Local Diagnostics Bundle"), callback = function() plugin:exportLocalDiagnosticsBundle() end },
    }
    if load_errors and #load_errors > 0 then
        items[#items + 1] = { text = _("Load Errors"), callback = function()
            plugin:showMessage(table.concat(load_errors, "\n"), 8)
        end }
    end
    return items
end

local function rebuildCache(plugin)
    if not plugin.shelf_sync or not plugin.download_dir then
        plugin:showMessage(_("Shelf sync not configured."), 3)
        return
    end
    local counts = plugin.shelf_sync:rebuildBookInfoCacheFromIndex(
        plugin.shelf_sync:resolveDownloadDir(plugin.download_dir))
    if counts.error then
        plugin:showMessage(T(_("Rebuild failed: %1"), counts.error), 4)
    else
        plugin:showMessage(T(_("Rebuild complete\nInserted: %1  Updated: %2  Skipped: %3"),
            counts.inserted, counts.updated, counts.skipped), 5)
    end
end

function M:buildMaintenanceItem(plugin)
    return {
        text = _("Maintenance"), sub_item_table = {
            { text = _("Validate Shelf ID"), callback = function() plugin:promptAndValidateShelfId(false) end },
            { text = _("Import KOReader Reading History"), callback = function() plugin:promptHistoricalImport() end },
            { text = _("Rebuild SimpleUI metadata cache"), callback = function() rebuildCache(plugin) end },
            { text = _("Cleanup"), sub_item_table = {
                { text = _("Quick Cleanup"), callback = function() plugin:runQuickCleanupWithConfirm() end },
                { text = _("Clear Sync Queues"), callback = function() plugin:clearSyncQueuesWithConfirm() end },
                { text = _("Clear Logs"), callback = function() plugin:clearLogsWithConfirm() end },
                { text = _("Clear Caches"), sub_item_table = {
                    { text = _("Clear Update Cache"), callback = function() plugin:clearUpdateCacheWithConfirm() end },
                    { text = _("Clear Unmatched Book Cache"), callback = function() plugin:clearUnmatchedBookCacheWithConfirm() end },
                    { text = _("Clear All Book Cache"), callback = function() plugin:clearAllBookCacheWithConfirm() end },
                    { text = _("Clear Not Found Hashes"), callback = function() plugin:clearNotFoundHashesWithConfirm() end },
                } },
                { text = _("Clear Individual Queues & History"), sub_item_table = {
                    { text = _("Clear Pending Progress"), callback = function() plugin:clearPendingProgressQueueWithConfirm() end },
                    { text = _("Clear Pending Sessions"), callback = function() plugin:clearPendingSessionsQueueWithConfirm() end },
                    { text = _("Clear Pending Metadata"), callback = function() plugin:clearPendingMetadataQueueWithConfirm() end },
                    { text = _("Clear Synced Metadata History"), callback = function() plugin:clearSyncedMetadataHistoryWithConfirm() end },
                    { text = _("Clear Shelf Tombstones"), callback = function() plugin:clearShelfTombstonesWithConfirm() end },
                    { text = _("Clear Pending Shelf Removals"), callback = function() plugin:clearPendingShelfRemovalsWithConfirm() end },
                } },
            } },
        },
    }
end

return M
