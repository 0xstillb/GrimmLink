local stubs = require("test.helpers.stub_koreader")
local restore_stubs = stubs.install()

package.loaded["main"] = nil
package.loaded["grimmlink_updater"] = nil
package.loaded["grimmlink_database"] = nil
package.loaded["grimmlink_shelf_sync"] = nil
package.loaded["grimmlink_api_client"] = nil
package.loaded["grimmlink_file_logger"] = nil
package.loaded["grimmlink_lifecycle_controller"] = nil
package.loaded["grimmlink_shelf_controller"] = nil
package.loaded["grimmlink_progress_controller"] = nil
package.loaded["grimmlink_session_controller"] = nil
package.loaded["grimmlink_maintenance_controller"] = nil
package.loaded["grimmlink_pending_sync_controller"] = nil
package.loaded["grimmlink_runtime_controller"] = nil
package.loaded["grimmlink_tracking_controller"] = nil
package.loaded["datastorage"] = nil
package.loaded["json"] = nil
package.loaded["logger"] = nil
local Grimmlink = require("main")
local UIManager = require("ui/uimanager")
local json = require("json")
local NetworkMgr = require("ui/network/manager")
local Dispatcher = require("dispatcher")
restore_stubs()

local function getMenuItemText(item)
    if not item then
        return nil
    end
    if item.text ~= nil then
        return item.text
    end
    if type(item.text_func) == "function" then
        local ok, value = pcall(item.text_func)
        if ok then
            return value
        end
    end
    return nil
end

local function findMenuItem(items, expected_text)
    for _, item in ipairs(items or {}) do
        if getMenuItemText(item) == expected_text then
            return item
        end
    end
    return nil
end

local function findMenuItemByContains(items, expected_part)
    for _, item in ipairs(items or {}) do
        local text = getMenuItemText(item)
        if type(text) == "string" and text:find(expected_part, 1, true) ~= nil then
            return item
        end
    end
    return nil
end

local function newDb()
    local db = {
        settings = {},
        book_cache_by_hash = {},
        book_cache_by_path = {},
        progress_state = {},
        pending_progress = {},
        pending_sessions = {},
        pending_metadata_items = {},
        synced_metadata_items = {},
        applied_remote_metadata_items = {},
        historical_import_sessions = {},
        book_cache_calls = {},
    }

    function db:getPluginSetting(key)
        return self.settings[key]
    end

    function db:savePluginSetting(key, value)
        self.settings[key] = value
        return true
    end

    function db:deletePluginSetting(key)
        self.settings[key] = nil
        return true
    end

    function db:isRemoteMetadataItemApplied(file_hash, item_type, dedupe_key)
        local key = table.concat({ file_hash or "", item_type or "", dedupe_key or "" }, "|")
        local item = self.applied_remote_metadata_items[key]
        return item ~= nil and item.status ~= "metadata_deleted" and item.status ~= "already_deleted"
    end

    function db:markRemoteMetadataItemApplied(item)
        local key = table.concat({
            item.file_hash or "",
            item.item_type or "",
            item.dedupe_key or "",
        }, "|")
        self.applied_remote_metadata_items[key] = item
        return true
    end

    function db:clearRemoteMetadataAppliedForFileHash(file_hash)
        for key, item in pairs(self.applied_remote_metadata_items) do
            if item.file_hash == file_hash then
                self.applied_remote_metadata_items[key] = nil
            end
        end
        return true
    end

    function db:getBookByHash(file_hash)
        return self.book_cache_by_hash[file_hash]
    end

    function db:getBookByFilePath(file_path)
        return self.book_cache_by_path[file_path]
    end

    function db:saveBookCache(file_path, file_hash, book_id, title, author)
        local entry = {
            file_path = file_path,
            file_hash = file_hash,
            book_id = book_id,
            title = title,
            author = author,
        }
        self.book_cache_calls[#self.book_cache_calls + 1] = entry
        if file_path then
            self.book_cache_by_path[file_path] = entry
        end
        if file_hash then
            self.book_cache_by_hash[file_hash] = entry
        end
        return true
    end

    function db:updateBookId(file_hash, book_id)
        local entry = self.book_cache_by_hash[file_hash]
        if entry then
            entry.book_id = book_id
        end
        return true
    end

    function db:getProgressState(file_hash)
        return self.progress_state[file_hash]
    end

    function db:upsertLocalProgressState(file_hash, state)
        local entry = self.progress_state[file_hash] or { file_hash = file_hash }
        for key, value in pairs(state or {}) do
            entry["local_" .. key] = value
        end
        self.progress_state[file_hash] = entry
        return true
    end

    function db:upsertRemoteProgressState(file_hash, state)
        local entry = self.progress_state[file_hash] or { file_hash = file_hash }
        for key, value in pairs(state or {}) do
            entry["remote_" .. key] = value
        end
        self.progress_state[file_hash] = entry
        return true
    end

    function db:setProgressLastAction(file_hash, last_action)
        local entry = self.progress_state[file_hash] or { file_hash = file_hash }
        entry.last_action = last_action
        self.progress_state[file_hash] = entry
        return true
    end

    function db:upsertPendingProgress(file_hash, payload_json, paused)
        local existing
        for _, item in ipairs(self.pending_progress) do
            if item.file_hash == file_hash and item.kind == "native" then
                existing = item
                break
            end
        end
        if existing then
            existing.paused = existing.paused or paused
            existing.payload_json = payload_json
            existing.retry_count = 0
            existing.last_retry_at = nil
            return true
        end
        self.pending_progress[#self.pending_progress + 1] = {
            id = #self.pending_progress + 1,
            file_hash = file_hash,
            kind = "native",
            paused = paused,
            payload_json = payload_json,
            retry_count = 0,
            last_retry_at = nil,
        }
        return true
    end

    function db:getPendingProgress(_limit)
        local rows = {}
        for _, item in ipairs(self.pending_progress) do
            if not item.paused then rows[#rows+1] = item end
        end
        return rows
    end

    function db:getPendingProgressCount(paused)
        local count = #self:getPendingProgress()
        return paused and #self.pending_progress - count or count
    end

    function db:isProgressPaused(hash)
        for _, item in ipairs(self.pending_progress) do
            if item.file_hash == hash then return item.paused == true end
        end
        return false
    end

    function db:deletePendingProgressByHash(hash)
        for i, item in ipairs(self.pending_progress) do
            if item.file_hash == hash then table.remove(self.pending_progress, i) return true end
        end
        return true
    end

    function db:getPausedProgress(hash)
        for _, item in ipairs(self.pending_progress) do
            if item.file_hash == hash and item.paused then return item end
        end
    end

    function db:deletePendingProgress(id, expected_payload, paused_hash)
        for index, item in ipairs(self.pending_progress) do
            if item.id == id then
                if paused_hash and (not item.paused or item.file_hash ~= paused_hash) then return false end
                if expected_payload and ((not paused_hash and item.paused) or item.payload_json ~= expected_payload) then
                    return false, "superseded"
                end
                table.remove(self.pending_progress, index)
                return true
            end
        end
        return false
    end

    function db:incrementPendingProgressRetry(id)
        for _, item in ipairs(self.pending_progress) do
            if item.id == id then
                item.retry_count = (item.retry_count or 0) + 1
                item.last_retry_at = os.time()
                return true
            end
        end
        return false
    end

    function db:addPendingSession(session)
        local copy = {}
        for key, value in pairs(session or {}) do
            copy[key] = value
        end
        copy.id = #self.pending_sessions + 1
        copy.retry_count = 0
        self.pending_sessions[#self.pending_sessions + 1] = copy
        return true
    end

    function db:getPendingSessions(_limit)
        return self.pending_sessions
    end

    function db:getPendingSessionCount()
        return #self.pending_sessions
    end

    function db:deletePendingSession(id)
        for index, item in ipairs(self.pending_sessions) do
            if item.id == id then
                table.remove(self.pending_sessions, index)
                return true
            end
        end
        return false
    end

    function db:incrementSessionRetryCount(id)
        for _, item in ipairs(self.pending_sessions) do
            if item.id == id then
                item.retry_count = (item.retry_count or 0) + 1
                return true
            end
        end
        return false
    end

    function db:updatePendingSessionBookId(id, book_id)
        for _, item in ipairs(self.pending_sessions) do
            if item.id == id then
                item.bookId = book_id
                return true
            end
        end
        return false
    end

    function db:markHistoricalSessionImported(book_hash, start_time, end_time, device_id)
        local key = table.concat({
            tostring(book_hash or ""),
            tostring(start_time or ""),
            tostring(end_time or ""),
            tostring(device_id or ""),
        }, "|")
        self.historical_import_sessions[key] = true
        return true
    end

    function db:isHistoricalSessionImported(book_hash, start_time, end_time, device_id)
        local key = table.concat({
            tostring(book_hash or ""),
            tostring(start_time or ""),
            tostring(end_time or ""),
            tostring(device_id or ""),
        }, "|")
        return self.historical_import_sessions[key] == true
    end

    function db:getHistoricalImportCount()
        local count = 0
        for _ in pairs(self.historical_import_sessions) do
            count = count + 1
        end
        return count
    end

    function db:upsertPendingMetadataItem(item)
        local existing = nil
        for _, row in ipairs(self.pending_metadata_items) do
            if row.file_hash == item.file_hash
                and row.item_type == item.item_type
                and row.dedupe_key == item.dedupe_key then
                existing = row
                break
            end
        end
        if existing then
            existing.book_id = item.book_id
            existing.book_file_id = item.book_file_id
            existing.payload_json = item.payload_json
            existing.retry_count = 0
            existing.last_retry_at = nil
            existing.updated_at = os.time()
            return true
        end

        self.pending_metadata_items[#self.pending_metadata_items + 1] = {
            id = #self.pending_metadata_items + 1,
            file_hash = item.file_hash,
            book_id = item.book_id,
            book_file_id = item.book_file_id,
            item_type = item.item_type,
            dedupe_key = item.dedupe_key,
            payload_json = item.payload_json,
            retry_count = 0,
            last_retry_at = nil,
            created_at = os.time(),
            updated_at = os.time(),
        }
        return true
    end

    function db:getPendingMetadataItems(_limit)
        return self.pending_metadata_items
    end

    function db:deletePendingMetadataItem(id)
        for index, row in ipairs(self.pending_metadata_items) do
            if row.id == id then
                table.remove(self.pending_metadata_items, index)
                return true
            end
        end
        return false
    end

    function db:incrementPendingMetadataRetry(id)
        for _, row in ipairs(self.pending_metadata_items) do
            if row.id == id then
                row.retry_count = (row.retry_count or 0) + 1
                row.last_retry_at = os.time()
                row.updated_at = os.time()
                return true
            end
        end
        return false
    end

    function db:markMetadataItemSynced(item)
        local existing = nil
        for _, row in ipairs(self.synced_metadata_items) do
            if row.file_hash == item.file_hash
                and row.item_type == item.item_type
                and row.dedupe_key == item.dedupe_key then
                existing = row
                break
            end
        end
        if existing then
            existing.book_id = item.book_id
            existing.server_id = item.server_id
            existing.synced_at = os.time()
            return true
        end

        self.synced_metadata_items[#self.synced_metadata_items + 1] = {
            file_hash = item.file_hash,
            book_id = item.book_id,
            item_type = item.item_type,
            dedupe_key = item.dedupe_key,
            server_id = item.server_id,
            synced_at = os.time(),
        }
        return true
    end

    function db:isMetadataItemSynced(file_hash, item_type, dedupe_key)
        for _, row in ipairs(self.synced_metadata_items) do
            if row.file_hash == file_hash and row.item_type == item_type and row.dedupe_key == dedupe_key then
                return true
            end
        end
        return false
    end

    function db:getPendingMetadataCount()
        return #self.pending_metadata_items
    end

    function db:deleteAllPendingMetadata()
        self.pending_metadata_items = {}
        return true
    end

    function db:clearSyncedMetadataHistory()
        self.synced_metadata_items = {}
        return true
    end

    function db:isTrackingEnabled(file_hash, file_path)
        self.book_tracking_state = self.book_tracking_state or {}
        local key = tostring(file_hash or "") .. "|" .. tostring(file_path or "")
        if self.book_tracking_state[key] == nil then
            return true
        end
        return self.book_tracking_state[key] == true
    end

    function db:setTrackingEnabled(file_hash, file_path, enabled)
        self.book_tracking_state = self.book_tracking_state or {}
        local key = tostring(file_hash or "") .. "|" .. tostring(file_path or "")
        self.book_tracking_state[key] = enabled == true
        return true
    end

    function db:toggleTracking(file_hash, file_path)
        local current = self:isTrackingEnabled(file_hash, file_path)
        local next_value = not current
        self:setTrackingEnabled(file_hash, file_path, next_value)
        return next_value
    end

    function db:getPendingCountsForFileHash(file_hash)
        local progress = 0
        local sessions = 0
        local metadata = 0
        for _, row in ipairs(self.pending_progress or {}) do
            if row.file_hash == file_hash then
                progress = progress + 1
            end
        end
        for _, row in ipairs(self.pending_sessions or {}) do
            if row.bookHash == file_hash or row.book_hash == file_hash then
                sessions = sessions + 1
            end
        end
        for _, row in ipairs(self.pending_metadata_items or {}) do
            if row.file_hash == file_hash then
                metadata = metadata + 1
            end
        end
        return { progress = progress, sessions = sessions, metadata = metadata }
    end

    function db:getShelfSyncEntryByLocalPath()
        return nil
    end

    function db:getShelfSyncEntry()
        return nil
    end

    function db:getBookCacheStats()
        return { total = 0, unmatched = 0, distinct_hashes = 0 }
    end

    function db:getUnmatchedCacheCount()
        return 0
    end

    function db:clearUnmatchedCache()
        return true
    end

    function db:getStaleCacheEntries()
        return {}
    end

    function db:getStaleCacheCount()
        return 0
    end

    function db:clearStaleCache()
        return true
    end

    function db:getPendingShelfRemovals()
        return {}
    end

    function db:upsertPendingShelfRemoval()
        return true
    end

    function db:deletePendingShelfRemoval()
        return true
    end

    function db:incrementPendingShelfRemovalRetryCount()
        return true
    end

    function db:getShelfSyncStats()
        return { total = 0, downloaded_by_grimmlink = 0 }
    end

    return db
end

local function newApi()
    local api = {
        calls = {},
        next_auth = { success = true, response = { status = "ok" }, code = 200 },
        next_book = { success = true, response = { id = 123, bookFileId = 456, title = "Demo", author = "Author" }, code = 200 },
        next_progress = { success = true, response = { currentPage = 20, totalPages = 100, percentage = 20, timestamp = 200, device = "other", deviceId = "device-b", source = "KOReader" }, code = 200 },
        next_pdf = { success = true, response = { currentPage = 40, totalPages = 100, percentage = 40, timestamp = 300, source = "WEB_READER" }, code = 200 },
        next_update_progress = { success = true, response = {}, code = 200 },
        next_update_pdf = { success = true, response = {}, code = 200 },
        next_session = { success = true, response = {}, code = 202 },
        next_session_batch = { success = true, response = { status = "ok" }, code = 200 },
        next_metadata_batch = { success = true, response = { ok = true, results = { annotations = {}, bookmarks = {} } }, code = 200 },
        next_metadata_pull = { success = true, response = { ok = true, items = {} }, code = 200 },
        next_async_metadata_start_error = nil,
        async_download_available = true,
        next_async_metadata_polls = {
            { status = "done", response = { ok = true, items = {} }, code = 200 },
        },
    }

    function api:init(...)
        self.init_args = { ... }
    end

    function api:setFallbackUrl(url)
        self.fallback_url = url
    end

    function api:testAuth()
        self.calls[#self.calls + 1] = { name = "testAuth" }
        return self.next_auth.success, self.next_auth.response, self.next_auth.code
    end

    function api:checkConnection(timeout)
        return self:testAuth(timeout)
    end

    function api:getBookByHash(hash)
        self.calls[#self.calls + 1] = { name = "getBookByHash", hash = hash }
        return self.next_book.success, self.next_book.response, self.next_book.code
    end

    function api:getProgress(hash, timeout)
        self.calls[#self.calls + 1] = { name = "getProgress", hash = hash, timeout = timeout }
        return self.next_progress.success, self.next_progress.response, self.next_progress.code
    end

    function api:updateProgress(payload)
        self.calls[#self.calls + 1] = { name = "updateProgress", payload = payload }
        return self.next_update_progress.success, self.next_update_progress.response, self.next_update_progress.code
    end

    function api:submitSession(payload)
        self.calls[#self.calls + 1] = { name = "submitSession", payload = payload }
        return self.next_session.success, self.next_session.response, self.next_session.code
    end

    function api:submitSessionBatch(book_id, book_hash, book_type, device, device_id, sessions)
        self.calls[#self.calls + 1] = {
            name = "submitSessionBatch",
            book_id = book_id,
            book_hash = book_hash,
            book_type = book_type,
            device = device,
            device_id = device_id,
            sessions = sessions,
        }
        return self.next_session_batch.success, self.next_session_batch.response, self.next_session_batch.code
    end

    function api:buildMetadataBatchPayload(book_id, book_hash, book_file_id, file_format, device, device_id, rating, annotations, bookmarks, pull_since, pull_limit)
        return {
            schemaVersion = 1,
            syncMode = "incremental",
            bookId = book_id,
            bookHash = book_hash,
            bookFileId = book_file_id,
            fileFormat = file_format,
            device = device,
            deviceId = device_id,
            since = pull_since,
            cursor = pull_since,
            limit = pull_limit,
            rating = rating,
            annotations = annotations or {},
            bookmarks = bookmarks or {},
        }
    end

    function api:submitMetadataBatch(payload)
        self.calls[#self.calls + 1] = { name = "submitMetadataBatch", payload = payload }
        return self.next_metadata_batch.success, self.next_metadata_batch.response, self.next_metadata_batch.code
    end

    function api:pullMetadata(book_id, book_hash, book_file_id, cursor, limit, item_type)
        self.calls[#self.calls + 1] = {
            name = "pullMetadata",
            book_id = book_id,
            book_hash = book_hash,
            book_file_id = book_file_id,
            cursor = cursor,
            limit = limit,
            item_type = item_type,
        }
        return self.next_metadata_pull.success, self.next_metadata_pull.response, self.next_metadata_pull.code
    end

    function api:isAsyncDownloadAvailable()
        return self.async_download_available
    end

    function api:startAsyncMetadataPull(book_id, book_hash, book_file_id, cursor, limit, item_type, opts)
        self.calls[#self.calls + 1] = {
            name = "startAsyncMetadataPull",
            book_id = book_id,
            book_hash = book_hash,
            book_file_id = book_file_id,
            cursor = cursor,
            limit = limit,
            item_type = item_type,
            opts = opts,
        }
        if self.next_async_metadata_start_error then
            return nil, self.next_async_metadata_start_error
        end
        return { id = "async-metadata-pull" }
    end

    function api:pollAsyncMetadataPull(handle)
        self.calls[#self.calls + 1] = { name = "pollAsyncMetadataPull", handle = handle }
        local next_poll = table.remove(self.next_async_metadata_polls, 1)
        if not next_poll then
            return "failed", "Missing async metadata poll result", nil, { transport_error = true }
        end
        return next_poll.status, next_poll.response, next_poll.code, next_poll.details
    end

    return api
end

local function newPlugin(overrides)
    local plugin = {
        enabled = true,
        server_url = "http://example.com",
        remote_url = "",
        local_url_nickname = "",
        remote_url_nickname = "",
        home_ssid = "",
        username = "reader",
        password = "secret-password",
        device_name = "KOReader",
        device_id = "device-1",
        auto_pull_on_open = true,
        auto_push_on_close = true,
        offline_queue_enabled = true,
        e_reader_friendly_mode = false,
        threshold_percent = 1.0,
        threshold_minutes = 5,
        threshold_pages = 5,
        session_min_seconds = 30,
        shelf_sync_enabled = false,
        shelf_id = 9,
        shelf_use_original_filename = true,
        two_way_shelf_delete_sync = false,
        delete_sdr_on_book_delete = false,
        auto_update_enabled = false,
        check_update_on_startup = false,
        update_channel = "stable",
        update_repo = "0xstillb/grimmlink",
        allow_prerelease_updates = false,
        metadata_sync_enabled = false,
        rating_sync_enabled = true,
        annotations_sync_enabled = true,
        bookmarks_sync_enabled = true,
        metadata_retry_max = 5,
        db = newDb(),
        api = newApi(),
        canRunAdapterTask = function() return false end,
        isOnline = function()
            return true
        end,
        ui = {
            document = {
                file = "/books/demo.epub",
                info = { has_pages = true },
                getCurrentPos = function()
                    return "/4"
                end,
                getXPointer = function()
                    return "/4"
                end,
                getCurrentPage = function()
                    return 4
                end,
                getPageCount = function()
                    return 100
                end,
            },
            paging = {
                getCurrentPage = function()
                    return 4
                end,
            },
            link = {
                addCurrentLocationToStack = function() end,
            },
            doc_settings = {
                readSetting = function()
                    return nil
                end,
            },
        },
    }

    for key, value in pairs(overrides or {}) do
        plugin[key] = value
    end

    return setmetatable(plugin, { __index = Grimmlink })
end

local function newDocSettings(initial)
    local store = initial or {}
    return {
        readSetting = function(self, key)
            return self._store[key]
        end,
        saveSetting = function(self, key, value)
            self._store[key] = value
            return true
        end,
        flush = function(self)
            self.flushed = true
        end,
        _store = store,
    }
end

local function installPdfBookmarkUi(plugin, pages)
    local annotations = {}
    for _, page in ipairs(pages or {}) do
        annotations[#annotations + 1] = {
            page = page,
            pageno = page,
            title = "Page " .. tostring(page),
        }
    end
    plugin.ui.annotation = {
        annotations = annotations,
        addItem = function(self, item)
            item.pageno = item.page
            local index = #self.annotations + 1
            for i, existing in ipairs(self.annotations) do
                if tonumber(item.page) < tonumber(existing.page) then
                    index = i
                    break
                end
            end
            table.insert(self.annotations, index, item)
            return index
        end,
    }
    plugin.ui.bookmark = {
        getBookmarkedPages = function()
            local bookmarked_pages = {}
            for _, item in ipairs(plugin.ui.annotation.annotations) do
                if not item.drawer then
                    bookmarked_pages[item.page] = { bookmark = true }
                end
            end
            return bookmarked_pages
        end,
    }
    return annotations
end

describe("GrimmLink helper methods", function()
    before_each(function()
        if UIManager.reset then
            UIManager:reset()
        end
        NetworkMgr.getCurrentNetwork = nil
        NetworkMgr.getCurrentSSID = nil
        NetworkMgr.getSSID = nil
    end)

    it("builds native EPUB progress payloads without bridge-specific fields or percentage", function()
        local plugin = newPlugin()
        plugin.send_reflowable_percentage = false
        local payload = plugin:prepareNativeProgressPayload({
            document = "hash-1",
            bookHash = "hash-1",
            bookId = 7,
            bookFileId = 9,
            fileFormat = "EPUB",
            progress = "/4",
            location = "/4",
            percentage = 12.5,
            currentPage = 4,
            totalPages = 100,
            device = "KOReader",
            deviceId = "device-1",
            timestamp = 123,
        })

        assert.are.equal("hash-1", payload.document)
        assert.are.equal("EPUB", payload.fileFormat)
        assert.are.equal(7, payload.bookId)
        assert.are.equal(9, payload.bookFileId)
        assert.are.equal("/4", payload.location)
        assert.is_nil(payload.percentage)
        assert.is_nil(payload.cfi)
        assert.is_nil(payload.rawKoreaderLocation)
    end)

    it("builds native EPUB progress payloads with percentage when reflowable percentage is enabled", function()
        local plugin = newPlugin()
        plugin.send_reflowable_percentage = true
        local payload = plugin:prepareNativeProgressPayload({
            document = "hash-1",
            bookHash = "hash-1",
            bookId = 7,
            bookFileId = 9,
            fileFormat = "EPUB",
            progress = "/4",
            location = "/4",
            percentage = 12.5,
            currentPage = 4,
            totalPages = 100,
            device = "KOReader",
            deviceId = "device-1",
            timestamp = 123,
        })

        assert.are.equal(12.5, payload.percentage)
        assert.is_nil(payload.cfi)
    end)

    it("builds native fixed-page payloads with percentage intact", function()
        local plugin = newPlugin()
        local payload = plugin:prepareNativeProgressPayload({
            document = "hash-pdf",
            bookHash = "hash-pdf",
            bookId = 17,
            bookFileId = 19,
            fileFormat = "PDF",
            progress = "40",
            location = "40",
            percentage = 40.0,
            currentPage = 40,
            totalPages = 100,
            device = "KOReader",
            deviceId = "device-1",
            timestamp = 123,
        })

        assert.are.equal("PDF", payload.fileFormat)
        assert.are.equal(40.0, payload.percentage)
    end)

    it("formats durations and detects book types", function()
        local plugin = newPlugin()
        assert.are.equal("0s", plugin:formatDuration(nil))
        assert.are.equal("1m 30s", plugin:formatDuration(90))
        assert.are.equal("PDF", plugin:getBookType("/books/manual.pdf"))
        assert.are.equal("CBX", plugin:getBookType("/books/comic.cbz"))
        assert.are.equal("EPUB", plugin:getBookType("/books/novel.epub"))
        assert.is_true(plugin:isReflowableFormat("/books/novel.epub", "EPUB", "EPUB"))
        assert.is_false(plugin:isReflowableFormat("/books/manual.pdf", "PDF", "PDF"))
        assert.is_true(plugin:isFixedPageFormat("/books/comic.cbz", "CBX", "CBX"))
        assert.is_false(plugin:isFixedPageFormat("/books/novel.epub", "EPUB", "EPUB"))
    end)

    it("prefers xpointer over numeric current position for reflowable snapshot", function()
        local plugin = newPlugin()
        plugin.ui.document.getCurrentPos = function()
            return 1
        end
        plugin.ui.document.getXPointer = function()
            return "/body/4/10"
        end

        local snapshot = plugin:getCurrentProgressSnapshot("hash-xp", "/books/demo.epub", 11, 12)
        assert.are.equal("/body/4/10", snapshot.location)
        assert.are.equal("/body/4/10", snapshot.progress)
    end)

    it("does not double-scale reflowable page-derived percentage", function()
        local plugin = newPlugin()
        plugin.send_reflowable_percentage = true
        plugin.ui.paging.getCurrentPage = function()
            return 55
        end
        plugin.ui.document.getCurrentPage = function()
            return 55
        end
        plugin.ui.document.getPageCount = function()
            return 16653
        end
        plugin.ui.document.getCurrentPos = function()
            return 55
        end
        plugin.ui.document.getXPointer = function()
            return "/body/55"
        end

        local snapshot = plugin:getCurrentProgressSnapshot("hash-epub", "/books/demo.epub", 11, 12)

        assert.are.equal(0.33, snapshot.percentage)
        assert.is_true(snapshot.percentage ~= 33.0)
    end)

    it("calculates a deterministic book hash", function()
        local plugin = newPlugin()
        local original_sha2_preload = package.preload["ffi/sha2"]
        package.preload["ffi/sha2"] = function()
            return {
                md5 = function(value)
                    return "md5:" .. tostring(value or "")
                end,
            }
        end
        local path = "grimmlink-hash-test.txt"
        local file = assert(io.open(path, "wb"))
        file:write("hash me")
        file:close()

        local hash = plugin:calculateBookHash(path)
        os.remove(path)
        package.preload["ffi/sha2"] = original_sha2_preload

        assert.is_string(hash)
        assert.is_true(hash:find("md5:") == 1)
    end)

    it("classifies remote progress conservatively", function()
        local plugin = newPlugin()

        assert.are.equal("remote_newer", plugin:compareOpenProgress(
            { percentage = 10, currentPage = 10, location = "/10", timestamp = 100 },
            { percentage = 20, currentPage = 20, location = "/20", timestamp = 200 },
            nil
        ))

        assert.are.equal("same", plugin:compareOpenProgress(
            { percentage = 20, currentPage = 20, location = "/20", timestamp = 200 },
            { percentage = 20, currentPage = 20, location = "/20", timestamp = 200 },
            {}
        ))

        assert.are.equal("local_newer", plugin:compareOpenProgress(
            { percentage = 30, currentPage = 30, location = "/30", timestamp = 300 },
            { percentage = 20, currentPage = 20, location = "/20", timestamp = 200 },
            {
                local_progress = "/30",
                local_location = "/30",
                local_percentage = 30,
                local_current_page = 30,
                local_total_pages = 100,
                local_timestamp = 300,
                remote_progress = "/20",
                remote_location = "/20",
                remote_percentage = 20,
                remote_current_page = 20,
                remote_total_pages = 100,
                remote_timestamp = 200,
            }
        ))

        assert.are.equal("conflict", plugin:compareOpenProgress(
            { percentage = 25, currentPage = 25, location = "/25", timestamp = nil },
            { percentage = 28, currentPage = 28, location = "/28", timestamp = nil },
            {
                local_progress = "/15",
                local_location = "/15",
                local_percentage = 15,
                local_current_page = 15,
                local_total_pages = 100,
                remote_progress = "/12",
                remote_location = "/12",
                remote_percentage = 12,
                remote_current_page = 12,
                remote_total_pages = 100,
            }
        ))
    end)

    it("presents a native prompt before jumping to a newer remote position", function()
        local plugin = newPlugin()
        plugin.current_session = { file_hash = "hash-3", file_path = "/books/demo.epub" }
        local jumped_location = nil
        plugin.jumpToLocation = function(_, location)
            jumped_location = location
            return true
        end
        plugin.api.next_progress = {
            success = true,
            response = {
                progress = "/remote",
                location = "/remote",
                percentage = 80,
                currentPage = 80,
                totalPages = 100,
                timestamp = 500,
                device = "other-device",
                deviceId = "device-b",
                source = "KOReader",
            },
            code = 200,
        }

        plugin:maybePullRemoteProgress("hash-3", "/books/demo.epub", 99, nil)
        assert.are.equal("getProgress", plugin.api.calls[1].name)
        assert.is_true(plugin.api.calls[1].timeout >= 10)
        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.is_true(tostring(dialog.title):find("Local:") ~= nil)
        dialog.buttons[1][2].callback()
        assert.are.equal("/remote", jumped_location)
    end)

    it("starts the open pull promptly and ignores a response after switching books", function()
        local plugin = newPlugin()
        local original = UIManager.scheduleIn
        local queue = {}
        UIManager.scheduleIn = function(_, delay, callback)
            queue[#queue + 1] = { delay = delay, callback = callback }
        end
        plugin.resolveBookByFilePath = function() return { file_hash = "quick-hash", book_id = 1 } end
        local respond
        plugin.runAdapterRequest = function(_, _, callback) respond = callback end
        plugin:scheduleOpenDocumentSession()
        assert.are.equal(0.1, queue[1].delay)
        table.remove(queue, 1).callback()
        assert.are.equal(0.1, queue[1].delay)
        table.remove(queue, 1).callback()
        assert.is_function(respond)
        local old_session = plugin.current_session
        respond(true, { location = "/80", progress = "/80", percentage = 80, timestamp = 500 }, 200)
        assert.are.equal(0.1, queue[1].delay)
        plugin.current_session = { file_hash = old_session.file_hash, file_path = old_session.file_path }
        UIManager.reset()
        table.remove(queue, 1).callback()
        UIManager.scheduleIn = original
        assert.is_nil(UIManager.getLastShown())
    end)

    it("does not show a progress dialog when the positions match", function()
        local plugin = newPlugin()
        plugin.current_session = { file_hash = "hash-same", file_path = "/books/demo.epub" }
        plugin.api.next_progress = { success = true, code = 200, response = {
            progress = "/4", location = "/4", percentage = 4,
            currentPage = 4, totalPages = 100, timestamp = 500,
        } }
        UIManager.reset()
        plugin:maybePullRemoteProgress("hash-same", "/books/demo.epub", 99, nil)
        assert.are.equal("getProgress", plugin.api.calls[1].name)
        assert.is_nil(UIManager.getLastShown())
    end)

    local indexed = "/body[1]/DocFragment[7]/body[1]/p[50]/text()[1].0"
    local compact = "/body/DocFragment[7]/body/p[50]/text().0"
    local function epubPull()
        local plugin = newPlugin()
        local s = { file_hash = "epub", file_path = "/books/demo.epub" }
        plugin.current_session = s
        plugin.ui.document.getXPointer = function() return indexed end
        plugin.ui.document.compareXPointers = function(_, a, b)
            if a == indexed and b == compact then return 0 end
            return 1
        end
        local here = plugin:getCurrentProgressSnapshot(s.file_hash, s.file_path)
        local remote = { fileFormat="EPUB", location=compact, currentPage=4, timestamp=500 }
        local function pull(manual)
            plugin:finishProgressPull({ session=s, file_hash=s.file_hash, file_path=s.file_path },
                nil, remote, 200, manual, true)
        end
        return plugin, here, pull, remote
    end

    it("compares indexed and compact EPUB pointers in the open document", function()
        local plugin, _, pull = epubPull()
        pull(false)
        assert.is_nil(plugin._progress_conflict_dialog)
        assert.is_false(plugin:isProgressPaused("epub"))
        pull(true)
        assert.is_nil(plugin._progress_conflict_dialog)
    end)

    it("resumes only the matching paused EPUB and stays quiet on the next pull", function()
        local plugin, here, pull = epubPull()
        plugin:pauseProgress("epub", plugin:prepareNativeProgressPayload(here))
        plugin:pauseProgress("other", {bookHash="other"})
        plugin.api.updateProgress = function() error("no upload needed") end
        plugin.applyRemoteProgress = function() error("no jump needed") end
        pull(false)
        assert.is_false(plugin:isProgressPaused("epub"))
        assert.is_true(plugin:isProgressPaused("other"))
        assert.is_nil(plugin._progress_conflict_dialog)
        pull(false)
        assert.is_nil(plugin._progress_conflict_dialog)
    end)

    it("keeps review for different, unverified or superseded EPUB positions", function()
        for _, reason in ipairs({"different", "unknown", "error", "missing", "offset", "hash", "bad", "race"}) do
            local plugin, here, pull = epubPull()
            local doc = plugin.ui.document
            if reason == "different" then doc.compareXPointers = function() return -1 end end
            if reason == "unknown" then doc.compareXPointers = function() return nil end end
            if reason == "error" then doc.compareXPointers = function() error("invalid") end end
            if reason == "missing" then doc.compareXPointers = nil end
            if reason == "offset" then here.location = indexed:gsub("%.0$", ".1") end
            if reason == "hash" then here.bookHash = "other" end
            if reason == "race" then plugin.db.deletePendingProgress = function() return false, "superseded" end end
            plugin:pauseProgress("epub", reason == "bad" and {} or here)
            pull(false)
            assert.is_true(plugin:isProgressPaused("epub"), reason)
            assert.is_not_nil(plugin._progress_conflict_dialog, reason)
        end
    end)

    it("shares a pending open pull with the manual action and offers an older remote position", function()
        local plugin = newPlugin()
        local session = { file_hash = "hash-shared", file_path = "/books/demo.epub" }
        plugin.current_session = session
        plugin.db.progress_state[session.file_hash] = {
            local_location = "/4", local_timestamp = 300,
            remote_location = "/2", remote_timestamp = 200,
        }
        local requests, completed = 0, 0
        local respond, jumped
        plugin.jumpToLocation = function(_, location)
            jumped = location
            return true
        end
        plugin.runAdapterRequest = function(_, _, callback)
            requests = requests + 1
            respond = callback
        end
        assert.is_true(plugin:maybePullRemoteProgress(session.file_hash, session.file_path, nil, nil, function()
            completed = completed + 1
        end))
        plugin:manualPullProgress()
        assert.are.equal(1, requests)
        assert.are.equal(0, completed)
        local waiting = UIManager.getLastShown()
        assert.are.equal("Pulling remote progress...", waiting.text)
        respond(true, { location = "/2", progress = "/2", timestamp = 200 }, 200)
        assert.are.equal(1, completed)
        assert.are.equal(waiting, UIManager.getLastClosed())
        assert.is_nil(session.progress_pull)
        local use_remote = UIManager.getLastShown().buttons[1][2]
        assert.are.equal("Use Remote", use_remote.text)
        assert.is_nil(jumped)
        use_remote.callback()
        assert.are.equal("/2", jumped)
    end)

    it("discards a background pull completed after the reader switches sessions", function()
        local plugin = newPlugin()
        local session = { file_hash = "hash-old", file_path = "/books/demo.epub" }
        plugin.current_session = session
        local respond
        plugin.runAdapterRequest = function(_, _, callback) respond = callback end
        plugin:manualPullProgress()
        local waiting = UIManager.getLastShown()
        plugin.current_session = { file_hash = session.file_hash, file_path = session.file_path }
        respond(true, { location = "/80", progress = "/80", timestamp = 500 }, 200)
        assert.is_nil(session.progress_pull)
        assert.are.equal(waiting, UIManager.getLastShown())
        assert.are.equal(waiting, UIManager.getLastClosed())
        assert.is_nil(plugin.db:getProgressState(session.file_hash))
    end)

    it("shows a retry message after a manual timeout and allows a new pull", function()
        local plugin = newPlugin()
        local session = { file_hash = "hash-retry", file_path = "/books/demo.epub" }
        plugin.current_session = session
        local respond, requests = nil, 0
        plugin.runAdapterRequest = function(_, _, callback)
            respond = callback
            requests = requests + 1
        end
        plugin:manualPullProgress()
        local waiting = UIManager.getLastShown()
        assert.are.equal("Pulling remote progress...", waiting.text)
        respond(false, "timeout (worker_http_inherited)")
        assert.are.equal(waiting, UIManager.getLastClosed())
        assert.is_nil(session.progress_pull)
        assert.is_truthy(table.concat(UIManager.getShownTexts(), " "):find("Try again", 1, true))
        plugin:manualPullProgress()
        assert.are.equal(2, requests)
    end)

    it("replaces an existing remote progress prompt instead of stacking dialogs", function()
        local plugin = newPlugin()
        local local_snapshot = {
            percentage = 10,
            currentPage = 10,
            totalPages = 100,
            timestamp = 100,
        }
        local first = plugin:showProgressConflictDialog("hash-dialog", local_snapshot, {
            percentage = 20,
            currentPage = 20,
            totalPages = 100,
            timestamp = 200,
        })
        local second = plugin:showProgressConflictDialog("hash-dialog", local_snapshot, {
            percentage = 30,
            currentPage = 30,
            totalPages = 100,
            timestamp = 300,
        })

        assert.are.equal(first, UIManager.getLastClosed())
        assert.are.equal(second, plugin._progress_conflict_dialog)
        assert.are.equal(second, UIManager.getLastShown())
        assert.are.equal("Keep Local", second.buttons[1][1].text)
        assert.are.equal("Use Remote", second.buttons[1][2].text)

        second.buttons[1][3].callback()
        assert.is_nil(plugin._progress_conflict_dialog)
        assert.are.equal(second, UIManager.getLastClosed())
    end)

    it("applies remote EPUB progress using native location only", function()
        local plugin = newPlugin()
        local location_jump = nil
        local page_jump = nil
        plugin.jumpToLocation = function(_, location, opts)
            location_jump = { location = location, opts = opts }
            return true
        end
        plugin.jumpToPage = function(_, page)
            page_jump = page
            return true
        end

        local applied = plugin:applyRemoteProgress({
            fileFormat = "EPUB",
            progress = "/remote",
            location = "/remote",
            percentage = 80,
            currentPage = 80,
            totalPages = 100,
        })

        assert.is_true(applied)
        assert.are.equal("/remote", location_jump.location)
        assert.is_false(location_jump.opts.allow_numeric_page)
        assert.is_nil(page_jump)
    end)

    it("rejects remote EPUB percentage fallback without native location", function()
        local plugin = newPlugin()
        plugin.jumpToPage = function()
            return true
        end

        local applied = plugin:applyRemoteProgress({
            fileFormat = "EPUB",
            percentage = 80,
            currentPage = 80,
            totalPages = 100,
        })

        assert.is_false(applied)
        assert.are.equal("No KOReader-native location available for this book.", plugin._last_progress_apply_error)
    end)

    it("rejects numeric-only remote EPUB location to avoid jumping to first page", function()
        local plugin = newPlugin()
        plugin.jumpToLocation = function()
            return true
        end

        local applied = plugin:applyRemoteProgress({
            fileFormat = "EPUB",
            location = "1",
            progress = "1",
            percentage = 80,
            currentPage = 80,
            totalPages = 100,
        })

        assert.is_false(applied)
        assert.are.equal("No KOReader-native location available for this book.", plugin._last_progress_apply_error)
    end)

    it("applies remote PDF progress using the native page first", function()
        local plugin = newPlugin()
        local page_jump = nil
        local location_jump = nil
        plugin.jumpToPage = function(_, page)
            page_jump = page
            return true
        end
        plugin.jumpToLocation = function(_, location)
            location_jump = location
            return true
        end

        local applied = plugin:applyRemoteProgress({
            fileFormat = "PDF",
            progress = "42",
            location = "42",
            percentage = 42,
            currentPage = 42,
            totalPages = 100,
        })

        assert.is_true(applied)
        assert.are.equal(42, page_jump)
        assert.is_nil(location_jump)
    end)

    it("jumps to the exact adjacent PDF page after a Local Pull and Use Remote", function()
        local plugin = newPlugin()
        local session = { file_hash = "hash-pdf-adjacent", file_path = "/books/demo.pdf" }
        plugin.current_session = session
        plugin.active_url_source = "local"
        plugin.ui.document.file = session.file_path
        plugin.view = { state = { page = 41 } }
        local reached, jumps = 41, {}
        plugin.ui.paging.current_page = reached
        plugin.ui.paging.getCurrentPage = nil
        function plugin.ui.paging:onGotoPage(page)
            jumps[#jumps + 1] = page
            reached = page
            self.current_page = page
            return true
        end
        plugin.api.next_progress = { success = true, code = 200, response = {
            fileFormat = "PDF", currentPage = 42, location = "42", percentage = 42,
            timestamp = 500,
        } }

        plugin:manualPullProgress()
        local dialog = UIManager.getLastShown()
        assert.are.equal("Use Remote", dialog.buttons[1][2].text)
        dialog.buttons[1][2].callback()
        assert.same({42}, jumps)
        assert.are.equal(42, reached)
        assert.are.equal(42, plugin.db:getProgressState(session.file_hash).local_current_page)
    end)

    it("does not substitute a location or percentage if an exact remote PDF page cannot be reached", function()
        local plugin = newPlugin()
        local pages = {}
        plugin.jumpToPage = function(_, page)
            pages[#pages + 1] = page
            return page ~= 42
        end
        plugin.jumpToLocation = function() error("a PDF page must not be replaced by a location") end

        local applied = plugin:applyRemoteProgress({
            fileFormat = "PDF", currentPage = 42, location = "42", percentage = 80,
        })
        assert.is_false(applied)
        assert.same({42}, pages)
    end)

    it("refreshes the visible PDF page after closing Use Remote if paging already holds the target", function()
        local plugin = newPlugin()
        local local_snapshot = { fileFormat = "PDF", currentPage = 41, location = "41" }
        local remote_snapshot = { fileFormat = "PDF", currentPage = 42, location = "42" }
        plugin.current_session = { file_hash = "hash-visible", file_path = "/books/demo.pdf" }
        plugin.ui.view = { state = { page = 41 } }
        plugin.ui.paging.current_page = 42
        local jumps, deferred, report = 0
        plugin.file_logger = { saveSyncReport = function(_, value) report = value end }
        function plugin.ui.paging:onGotoPage(page)
            assert.are.equal(42, page)
            jumps = jumps + 1
            plugin.ui.view.state.page = page
            return true
        end

        local original_next_tick = UIManager.nextTick
        UIManager.nextTick = function(_, action) deferred = action end
        local ok, err = pcall(function()
            local dialog = plugin:showProgressConflictDialog("hash-visible", local_snapshot, remote_snapshot)
            dialog.buttons[1][2].callback()
            assert.are.equal(dialog, UIManager.getLastClosed())
            assert.is_function(deferred)
            assert.are.equal(0, jumps)
            deferred()
            assert.are.equal(1, jumps)
            assert.are.equal(42, plugin.ui.view.state.page)
            assert.are.equal(42, plugin.db:getProgressState("hash-visible").local_current_page)
            assert.is_truthy(report:find("Visible page: 42", 1, true))
        end)
        UIManager.nextTick = original_next_tick
        assert.is_true(ok, err)
    end)

    it("does not save remote progress if ReaderView remains on the old PDF page", function()
        local plugin = newPlugin()
        plugin.ui.view = { state = { page = 41 } }
        plugin.ui.paging.current_page = 41
        function plugin.ui.paging:onGotoPage(page)
            self.current_page = page
            return true
        end
        local report
        plugin.file_logger = { saveSyncReport = function(_, value) report = value end }
        local dialog = plugin:showProgressConflictDialog("hash-stale-view",
            { fileFormat = "PDF", currentPage = 41 }, { fileFormat = "PDF", currentPage = 42 })
        dialog.buttons[1][2].callback()
        assert.is_nil(plugin.db:getProgressState("hash-stale-view"))
        assert.is_truthy(report:find("Result: failed", 1, true))
        assert.is_truthy(report:find("Visible page: 41", 1, true))
        assert.is_truthy(report:find("Target page: 42", 1, true))
    end)

    it("rejects invalid page numbers without asking KOReader to jump", function()
        local plugin = newPlugin()
        local attempts = 0
        plugin.ui.paging.onGotoPage = function() attempts = attempts + 1 end
        for _, page in ipairs({0, 1.5, 101, math.huge}) do
            assert.is_false(plugin:jumpToPage(page))
        end
        assert.are.equal(0, attempts)
    end)

    it("pauses conflicts across replay and close without blocking another book", function()
        local plugin = newPlugin()
        local total = 0
        plugin.api.updateProgress = function(_, payload)
            total = total + 1
            if payload.bookHash == "paused" then return false, {conflictDetected=true}, 200 end
            return true, {}, 200
        end
        local snapshot = { bookHash="paused", fileFormat="PDF", currentPage=4, timestamp=100 }
        plugin:queueProgressSnapshot(snapshot, snapshot)
        plugin:queueProgressSnapshot({bookHash="normal"}, {bookHash="normal", fileFormat="PDF", currentPage=5})
        local synced, failed, paused = plugin:syncPendingProgress(true)
        assert.are.same({1,0,1}, {synced,failed,paused})
        plugin:queueProgressSnapshot(snapshot, snapshot)
        assert.is_false(plugin:pushProgressSnapshot(snapshot, "close", true))
        for _round=1,3 do plugin:syncPendingProgress(true) end
        assert.are.equal(2, total)
        assert.is_true(plugin:isProgressPaused("paused"))
        assert.are.equal(0, plugin.db:getPendingProgressCount())
        assert.are.equal(1, plugin.db:getPendingProgressCount(true))
    end)

    it("defers a conflict until a successful remote jump or a confirmed guarded local write", function()
        local plugin = newPlugin()
        local s = {file_hash="review", file_path="/books/demo.epub"}
        plugin.current_session = s
        local local_pos = plugin:getCurrentProgressSnapshot(s.file_hash, s.file_path)
        local remote = {fileFormat="EPUB", location="/9", timestamp=110, revision=string.rep("a",64), bookUpdatedAt=110}
        plugin.api.updateProgress = function() return false, {status="conflict"}, 200 end
        assert.is_false(plugin:pushProgressSnapshot(local_pos,"manual",true))
        assert.is_true(plugin:isProgressPaused("review"))
        local dialog = plugin:showProgressConflictDialog("review", local_pos, remote)
        dialog.buttons[1][3].callback()
        assert.is_true(plugin:isProgressPaused("review"))
        plugin.applyRemoteProgress = function() return false end
        plugin:showProgressConflictDialog("review",local_pos,remote).buttons[1][2].callback()
        assert.is_true(plugin:isProgressPaused("review"))
        local puts, pulls = 0, 0
        plugin.runAdapterRequest = function(self, work, callback) callback(work(self.api)) end
        plugin.manualPullProgress = function() pulls = pulls + 1 end
        plugin.api.updateProgress = function(_, payload)
            puts = puts + 1
            assert.are.equal(remote.revision,payload.expectedRevision)
            assert.are.equal(110,payload.expectedUpdatedAt)
            if puts == 1 then return false, {status="conflict"}, 200 end
            return true, {}, 200
        end
        plugin:showProgressConflictDialog("review",local_pos,remote).buttons[1][1].callback()
        assert.are.equal(0,puts)
        UIManager:getLastShown().buttons[1][1].callback()
        assert.are.equal(1,pulls)
        assert.is_true(plugin:isProgressPaused("review"))
        plugin:sendReviewedProgress(s,local_pos,remote)
        assert.are.equal(2,puts)
        assert.is_false(plugin:isProgressPaused("review"))
        plugin:pauseProgress("review",local_pos)
        plugin.applyRemoteProgress = function() return true end
        plugin:showProgressConflictDialog("review",local_pos,remote).buttons[1][2].callback()
        assert.is_false(plugin:isProgressPaused("review"))
    end)

    it("queues native progress while offline and replays it later", function()
        local plugin = newPlugin()
        plugin.isOnline = function()
            return false
        end

        local snapshot = {
            document = "hash-5",
            bookHash = "hash-5",
            bookId = 21,
            fileFormat = "EPUB",
            progress = "/11",
            location = "/11",
            percentage = 11,
            currentPage = 11,
            totalPages = 100,
            device = "KOReader",
            deviceId = "device-1",
            timestamp = 700,
        }

        assert.is_false(plugin:pushProgressSnapshot(snapshot, "close", true))
        assert.are.equal(1, #plugin.db.pending_progress)
        assert.are.equal("native", plugin.db.pending_progress[1].kind)

        plugin.isOnline = function()
            return true
        end
        local update_calls = {}
        plugin.api.updateProgress = function(_, payload)
            update_calls[#update_calls + 1] = payload
            return true, {}, 200
        end

        local synced, failed = plugin:syncPendingProgress(true)
        assert.are.equal(1, synced)
        assert.are.equal(0, failed)
        assert.are.equal(1, #update_calls)
        assert.are.equal("hash-5", update_calls[1].bookHash)
        assert.are.equal(0, #plugin.db.pending_progress)
    end)

    it("queues close progress before scheduled sync so document close is not blocked by an immediate push", function()
        local plugin = newPlugin()
        local update_calls = 0
        local schedule_calls = 0
        local scheduled_opts = nil

        plugin.api.updateProgress = function()
            update_calls = update_calls + 1
            return true, {}, 200
        end
        plugin.schedulePendingSync = function(_, _label, _delay, opts)
            schedule_calls = schedule_calls + 1
            scheduled_opts = opts
        end
        plugin.ui.document.getCurrentPos = function()
            return "/100"
        end
        plugin.ui.document.getXPointer = function()
            return "/100"
        end
        plugin.ui.document.getCurrentPage = function()
            return 100
        end
        plugin.ui.paging.getCurrentPage = function()
            return 100
        end
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-close-100",
            book_id = 21,
            book_file_id = 22,
            start_time = os.time() - 120,
            start_snapshot = {
                percentage = 90,
                currentPage = 90,
                totalPages = 100,
                location = "/90",
            },
            book_type = "EPUB",
        }

        assert.is_true(plugin:endSession({ reason = "close" }))
        assert.are.equal(0, update_calls)
        assert.are.equal(1, #plugin.db.pending_progress)
        assert.are.equal("native", plugin.db.pending_progress[1].kind)
        assert.are.equal(1, schedule_calls)
        assert.are.equal(10, scheduled_opts.progress_limit)
        assert.are.equal(25, scheduled_opts.session_limit)
    end)

    it("captures sessions and queues progress without an API client while offline", function()
        local plugin = newPlugin({
            api = nil,
            isOnline = function()
                return false
            end,
        })
        plugin.calculateBookHash = function()
            return "offline-hash"
        end

        plugin:startSession()
        assert.is_not_nil(plugin.current_session)
        assert.are.equal(nil, plugin.current_session.book_id)

        plugin.ui.document.getCurrentPos = function()
            return "/12"
        end
        plugin.ui.document.getXPointer = function()
            return "/12"
        end
        plugin.ui.document.getCurrentPage = function()
            return 12
        end
        plugin.ui.paging.getCurrentPage = function()
            return 12
        end
        plugin.current_session.start_time = os.time() - 120
        plugin.current_session.start_snapshot = {
            percentage = 4,
            currentPage = 4,
            totalPages = 100,
            location = "/4",
        }

        assert.is_true(plugin:endSession({ reason = "close" }))
        assert.are.equal(1, #plugin.db.pending_sessions)
        assert.are.equal(1, #plugin.db.pending_progress)
        assert.are.equal("native", plugin.db.pending_progress[1].kind)
    end)

    it("uses native progress when opening a PDF", function()
        local plugin = newPlugin()
        plugin.ui.document.file = "/books/demo.pdf"
        plugin.resolveBookByFilePath = function()
            return {
                file_hash = "hash-pdf-native",
                book_id = 52,
                book_file_id = 53,
                title = "Native PDF",
            }
        end
        plugin.resolveBookByHash = function()
            return {
                book_id = 52,
                bookFileId = 53,
                title = "Native PDF",
            }
        end
        plugin.getCurrentProgressSnapshot = function()
            return {
                percentage = 10,
                currentPage = 10,
                totalPages = 100,
                timestamp = 100,
            }
        end
        plugin.isTrackingEnabled = function()
            return true
        end
        local native_pulls = 0
        plugin.maybePullRemoteProgress = function()
            native_pulls = native_pulls + 1
        end
        plugin.schedulePendingSync = function() end

        plugin:startSession()

        assert.are.equal(1, native_pulls)
    end)

    it("leaves pending queues untouched when the API client is not ready", function()
        local plugin = newPlugin({
            api = {},
        })
        plugin.db.pending_progress = {
            {
                id = 1,
                file_hash = "hash-api-not-ready",
                kind = "native",
                payload_json = {
                    bookHash = "hash-api-not-ready",
                    percentage = 42,
                },
                retry_count = 0,
            },
        }
        plugin.db.pending_sessions = {
            {
                id = 1,
                bookId = 21,
                bookHash = "hash-api-not-ready",
                bookType = "EPUB",
                device = "KOReader",
                deviceId = "device-1",
                startTime = "2026-05-26T00:00:00Z",
                endTime = "2026-05-26T00:02:00Z",
                durationSeconds = 120,
                startProgress = 40,
                endProgress = 42,
                progressDelta = 2,
                startLocation = "/40",
                endLocation = "/42",
                currentPage = 42,
                totalPages = 100,
            },
        }

        local progress_synced, progress_failed = plugin:syncPendingProgress(true)
        local sessions_synced, sessions_failed = plugin:syncPendingSessions(true)

        assert.is_false(plugin:isApiReady())
        assert.are.equal(0, progress_synced)
        assert.are.equal(0, progress_failed)
        assert.are.equal(0, sessions_synced)
        assert.are.equal(0, sessions_failed)
        assert.are.equal(1, #plugin.db.pending_progress)
        assert.are.equal(1, #plugin.db.pending_sessions)
    end)

    it("throttles automatic pending sync scheduling during the cooldown window", function()
        local plugin = newPlugin()
        local sync_calls = 0
        plugin.syncPendingNow = function()
            sync_calls = sync_calls + 1
        end

        plugin:schedulePendingSync("first auto sync", 0, {
            respect_cooldown = true,
            cooldown_seconds = 300,
        })
        plugin:schedulePendingSync("second auto sync", 0, {
            respect_cooldown = true,
            cooldown_seconds = 300,
        })

        assert.are.equal(1, sync_calls)
    end)

    it("schedules short follow-up pending sync rounds while backlog remains", function()
        local plugin = newPlugin()
        local seen_followup_rounds = {}
        local seen_respect_cooldown = {}
        local sync_calls = 0
        plugin.syncPendingNow = function(_, _, opts)
            sync_calls = sync_calls + 1
            seen_followup_rounds[sync_calls] = opts and opts._followup_rounds_left
            if seen_followup_rounds[sync_calls] == nil then
                seen_followup_rounds[sync_calls] = "initial"
            end
            if opts ~= nil then
                seen_respect_cooldown[sync_calls] = opts.respect_cooldown
            else
                seen_respect_cooldown[sync_calls] = nil
            end
            if sync_calls == 1 then
                return {
                    processed_total = 5,
                    queue_remaining = {
                        pending_progress = 2,
                        pending_sessions = 0,
                        pending_metadata = 0,
                    },
                }
            elseif sync_calls == 2 then
                return {
                    processed_total = 4,
                    queue_remaining = {
                        pending_progress = 0,
                        pending_sessions = 1,
                        pending_metadata = 0,
                    },
                }
            end
            return {
                processed_total = 1,
                queue_remaining = {
                    pending_progress = 0,
                    pending_sessions = 0,
                    pending_metadata = 0,
                },
            }
        end

        plugin:schedulePendingSync("batched pending sync", 0, {
            followup_rounds = 2,
            followup_delay_seconds = 0,
            respect_cooldown = true,
            cooldown_seconds = 300,
        })

        assert.are.equal(3, sync_calls)
        assert.are.same({ "initial", 1, 0 }, seen_followup_rounds)
        assert.are.same({ true, false, false }, seen_respect_cooldown)
    end)

    it("queues exit progress without running a full pending sync on exit", function()
        local plugin = newPlugin()
        local full_sync_calls = 0
        local scheduled_sync_calls = 0
        plugin.syncPendingNow = function()
            full_sync_calls = full_sync_calls + 1
        end
        plugin.schedulePendingSync = function()
            scheduled_sync_calls = scheduled_sync_calls + 1
        end
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-exit",
            book_id = 21,
            book_file_id = 22,
            start_time = os.time() - 120,
            start_snapshot = {
                percentage = 50,
                currentPage = 50,
                totalPages = 100,
                location = "/50",
            },
            book_type = "EPUB",
        }

        plugin:onExit()
        assert.are.equal(0, full_sync_calls)
        assert.are.equal(1, scheduled_sync_calls)
        assert.are.equal(1, #plugin.db.pending_progress)
    end)

    it("uses bookType when batching reading sessions", function()
        local plugin = newPlugin()
        plugin.db.pending_sessions = {
            {
                id = 1,
                bookId = 99,
                bookHash = "hash-7",
                bookType = "PDF",
                device = "KOReader",
                deviceId = "device-1",
                startTime = "2026-05-07T00:00:00Z",
                endTime = "2026-05-07T00:05:00Z",
                durationSeconds = 300,
                duration_formatted = "5m 0s",
                startProgress = 10,
                endProgress = 20,
                progressDelta = 10,
                startLocation = "/10",
                endLocation = "/20",
                currentPage = 20,
                totalPages = 100,
            },
            {
                id = 2,
                bookId = 99,
                bookHash = "hash-7",
                bookType = "PDF",
                device = "KOReader",
                deviceId = "device-1",
                startTime = "2026-05-07T00:06:00Z",
                endTime = "2026-05-07T00:10:00Z",
                durationSeconds = 240,
                duration_formatted = "4m 0s",
                startProgress = 20,
                endProgress = 30,
                progressDelta = 10,
                startLocation = "/20",
                endLocation = "/30",
                currentPage = 30,
                totalPages = 100,
            },
        }

        local batch_calls = {}
        plugin.api.submitSessionBatch = function(_, book_id, book_hash, book_type, device, device_id, sessions)
            batch_calls[#batch_calls + 1] = {
                book_id = book_id,
                book_hash = book_hash,
                book_type = book_type,
                device = device,
                device_id = device_id,
                sessions = sessions,
            }
            return true, { status = "ok" }, 200
        end

        local synced, failed = plugin:syncPendingSessions(true)
        assert.are.equal(2, synced)
        assert.are.equal(0, failed)
        assert.are.equal(1, #batch_calls)
        assert.are.equal("PDF", batch_calls[1].book_type)
        assert.are.equal(2, #batch_calls[1].sessions)
    end)

    it("caches successful book matches by hash", function()
        local plugin = newPlugin()
        plugin.api.next_book = {
            success = true,
            response = {
                id = 123,
                bookFileId = 456,
                title = "Demo Book",
                author = "Author",
            },
            code = 200,
        }

        local matched = plugin:resolveBookByHash("/books/demo.epub", "hash-8", true)
        assert.is_not_nil(matched)
        assert.are.equal(123, matched.book_id)
        assert.are.equal(456, matched.bookFileId)
        assert.are.equal("/books/demo.epub", plugin.db.book_cache_calls[1].file_path)
        assert.are.equal("hash-8", plugin.db.book_cache_calls[1].file_hash)
    end)

    it("uploads edited notes with the original key and skips unchanged metadata", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_path = "/books/demo.epub", file_hash = "edit", book_id = 70 }
        plugin.ui.document.file = ctx.file_path
        local entry = { page = "/body/a", pos0 = "/body/a", pos1 = "/body/b", drawer = "lighten",
            text = "line", note = "first", datetime = "2026-05-01" }
        plugin.ui.doc_settings = newDocSettings({ annotations = { entry } })
        local function queue()
            return plugin:queueMetadataFromContext(ctx, plugin:extractMetadataForContext(ctx), "test").queued
        end
        assert.are.equal(1, queue())
        local first = plugin.db.pending_metadata_items[1]
        plugin:markMetadataRowSynced(first)
        assert.are.equal(0, queue())
        entry.note = "second"
        assert.are.equal(1, queue())
        assert.are.equal(first.dedupe_key, plugin.db.pending_metadata_items[1].dedupe_key)
    end)

    it("queues an EPUB CFI only from the matching open document", function()
        local plugin = newPlugin({metadata_sync_enabled = true})
        local ctx = {file_hash="epub", file_path="/books/epub.epub", book_id=70}
        plugin.ui.document = { file=ctx.file_path, getEPubCFIFromXPointer=function(_, xp)
            if xp == "/body/a" then return "epubcfi(/6/4!/4/2)" end
        end }
        local items = {bookmarks={{page="/body/a", pageno=100}}}
        plugin:queueMetadataFromContext(ctx, items, "test")
        ctx.file_path, ctx.file_hash = "/books/different.epub", "another"
        plugin:queueMetadataFromContext(ctx, items, "test")
        local rows = plugin.db.pending_metadata_items
        local first = plugin:buildMetadataBookmarkPayload(rows[1], json.decode(rows[1].payload_json))
        assert.are.equal("epubcfi(/6/4!/4/2)", first.location.cfi)
        assert.are.equal("/body/a", first.location.pos0)
        assert.is_nil(first.page)
        assert.is_nil(json.decode(rows[2].payload_json).cfi)
    end)

    it("round trips EPUB anchors and accepts remote edits without echoing imports", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_path = "/books/demo.epub", file_hash = "ep", book_id = 70 }
        plugin.ui.document.file = ctx.file_path
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        local bm = plugin:buildMetadataBookmarkPayload({}, { page = "/body/a", pageno = 91 })
        assert.are.equal("/body/a", bm.location.pos0)
        assert.is_nil(bm.page)
        local items = {
            { type = "bookmark", dedupeKey = "b", contentHash = "v1", payload = { pos0 = "/body/a", notes = "one" } },
            { type = "annotation", dedupeKey = "a", payload = { pos0 = "/body/b", pos1 = "/body/c", text = "text" } },
            { type = "rating", dedupeKey = "r", payload = { value = 7, scale = 10 } },
        }
        assert.are.equal(3, plugin:applyPulledMetadataItems(ctx, items).applied)
        items[1].contentHash, items[1].payload.notes = "v2", "two"
        assert.are.equal(1, plugin:applyPulledMetadataItems(ctx, items).applied)
        local entries = plugin.ui.doc_settings._store.annotations
        assert.are.equal(2, #entries)
        assert.are.equal("two", entries[1].note)
        assert.are.equal("/body/b", entries[2].page)
        local values = plugin:extractMetadataForContext(ctx)
        assert.are.equal(1, #values.bookmarks)
        assert.are.equal(0, plugin:queueMetadataFromContext(ctx, values, "close").queued)
        entries[1].note = "local"
        assert.are.equal(1, plugin:queueMetadataFromContext(ctx, plugin:extractMetadataForContext(ctx), "edit").queued)
    end)

    it("round trips PDF positions and bounding boxes without table addresses", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_path = "/books/demo.pdf", file_hash = "pdf", book_id = 70 }
        plugin.ui.document.file = ctx.file_path
        local entry = { text = "line", page = 12, pos0 = { page = 12, x = 1, y = 2 },
            pos1 = { page = 12, x = 3, y = 4 }, pboxes = {{ x = 1, y = 2, w = 3, h = 4 }} }
        plugin.ui.doc_settings = newDocSettings({ annotations = { entry } })
        local payload = plugin:extractMetadataForContext(ctx).highlights[1]
        assert.is_nil(payload.pos0:find("table:"))
        local restored = plugin:buildRemoteAnnotationEntry({ type = "annotation" },
            plugin:buildMetadataAnnotationPayload({}, payload))
        assert.are.equal(12, restored.page)
        assert.are.same(entry.pos0, restored.pos0)
        assert.are.same(entry.pos1, restored.pos1)
        assert.are.same(entry.pboxes, restored.pboxes)
    end)

    it("queues metadata items on close and dedupes on repeated close", function()
        local plugin = newPlugin()
        plugin.extractMetadataForContext = function()
            return {
                rating = { raw = 4, normalized = 8 },
                highlights = {
                    {
                        text = "Quote A",
                        note = "Note A",
                        datetime = "2026-05-27T10:00:00Z",
                        pos0 = "xp-1",
                        pos1 = "xp-2",
                    },
                },
                bookmarks = {
                    {
                        page = "12",
                        datetime = "2026-05-27T10:05:00Z",
                    },
                },
                counts = {
                    rating_present = true,
                    highlights_count = 1,
                    notes_count = 1,
                    bookmarks_count = 1,
                },
            }
        end
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-meta-close",
            book_id = 50,
            book_file_id = 60,
            start_time = os.time() - 100,
            start_snapshot = {
                percentage = 20,
                currentPage = 20,
                totalPages = 100,
                location = "/20",
            },
            book_type = "EPUB",
        }

        assert.is_true(plugin:endSession({ reason = "close" }))
        assert.are.equal(3, #plugin.db.pending_metadata_items)

        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-meta-close",
            book_id = 50,
            book_file_id = 60,
            start_time = os.time() - 100,
            start_snapshot = {
                percentage = 25,
                currentPage = 25,
                totalPages = 100,
                location = "/25",
            },
            book_type = "EPUB",
        }
        assert.is_true(plugin:endSession({ reason = "close" }))
        assert.are.equal(3, #plugin.db.pending_metadata_items)
    end)

    it("queues metadata during manual sync when a current session exists", function()
        local plugin = newPlugin()
        plugin.extractMetadataForContext = function()
            return {
                rating = { raw = 5, normalized = 10 },
                highlights = {},
                bookmarks = {},
                counts = {
                    rating_present = true,
                    highlights_count = 0,
                    notes_count = 0,
                    bookmarks_count = 0,
                },
            }
        end
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-meta-manual",
            book_id = 70,
            book_file_id = 71,
        }
        plugin.isOnline = function()
            return false
        end

        plugin:syncPendingNow(false)
        assert.are.equal(1, #plugin.db.pending_metadata_items)
        assert.are.equal("rating", plugin.db.pending_metadata_items[1].item_type)
    end)

    it("displays interactive 202 receipts without dropping progress or metadata", function()
        local p = newPlugin({ metadata_sync_enabled = true, refreshApiClient = function() return true end })
        local function queued() return false, {status="queued"}, 202 end
        p.api.updateProgress = queued
        p.api.submitMetadataBatch = queued
        p.db.pending_metadata_items = {{
            id=42, book_id=1, file_hash="hash", item_type="rating", dedupe_key="r1",
            payload_json=json.encode({rating=4}), retry_count=0,
        }}
        p:queueProgressSnapshot({bookHash="hash",fileFormat="PDF",currentPage=12})
        local synced, failed = p:syncPendingProgress(false, 10, true)
        assert.same({0,0}, {synced,failed})
        assert.are.equal("Position queued on Adapter", UIManager:getLastShown().text)
        assert.are.equal(1, p.db:getPendingProgressCount())
        synced, failed = p:syncPendingMetadata(false)
        assert.same({0,0}, {synced,failed})
        assert.are.equal("Metadata queued on Adapter", UIManager:getLastShown().text)
        assert.are.equal(1, #p.db.pending_metadata_items)
        assert.are.equal(2, p._adapter_accepted)
    end)

    it("syncs pending metadata rows using per-item statuses", function()
        local plugin = newPlugin({
            metadata_sync_enabled = true,
        })
        plugin.db.pending_metadata_items = {
            {
                id = 1,
                file_hash = "hash-meta-sync",
                book_id = 70,
                book_file_id = 71,
                item_type = "rating",
                dedupe_key = "r-1",
                payload_json = json.encode({ rating = 4, datetime = "2026-05-27T00:00:00Z" }),
                retry_count = 0,
            },
            {
                id = 2,
                file_hash = "hash-meta-sync",
                book_id = 70,
                book_file_id = 71,
                item_type = "annotation",
                dedupe_key = "a-1",
                payload_json = json.encode({ text = "Highlight", pos0 = "xp-1", pos1 = "xp-2" }),
                retry_count = 0,
            },
            {
                id = 3,
                file_hash = "hash-meta-sync",
                book_id = 70,
                book_file_id = 71,
                item_type = "bookmark",
                dedupe_key = "b-1",
                payload_json = json.encode({ title = "Bookmark", page = "12" }),
                retry_count = 0,
            },
        }
        local cursor_key = plugin:metadataCursorKey("hash-meta-sync", 70, 71)
        plugin.db.settings[cursor_key] = "2026-06-05T00:00:00Z"
        plugin.api.next_metadata_batch = {
            success = true,
            response = {
                ok = true,
                push = {
                    ok = true,
                    results = {
                        rating = { dedupeKey = "r-1", itemType = "rating", status = "synced", serverId = "11" },
                        annotations = { { dedupeKey = "a-1", itemType = "annotation", status = "duplicate", serverId = "12" } },
                        bookmarks = { { dedupeKey = "b-1", itemType = "bookmark", status = "updated", serverId = "13" } },
                    },
                },
                pull = {
                    ok = true,
                    nextCursor = "2026-06-05T00:01:00Z",
                    items = {
                        { id = "remote-1", type = "annotation", bookId = 70, dedupeKey = "remote-a-1" },
                    },
                },
            },
            code = 200,
        }

        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(3, synced)
        assert.are.equal(0, failed)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
        assert.are.equal(4, #plugin.db.synced_metadata_items)
        assert.are.equal("2026-06-05T00:00:00Z", plugin.api.calls[1].payload.since)
        assert.are.equal("2026-06-05T00:00:00Z", plugin.api.calls[1].payload.cursor)
        assert.are.equal(100, plugin.api.calls[1].payload.limit)
        assert.are.equal("2026-06-05T00:01:00Z", plugin.db.settings[cursor_key])
    end)

    it("stores and returns valid ISO metadata cursors", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local cursor = "2026-06-05T00:00:00Z"
        local cursor_key = plugin:metadataCursorKey("hash-valid-cursor", 70, 71)

        assert.is_true(plugin:saveMetadataCursor("hash-valid-cursor", 70, 71, cursor))
        assert.are.equal(cursor, plugin.db.settings[cursor_key])
        assert.are.equal(cursor, plugin:getMetadataCursor("hash-valid-cursor", 70, 71))
    end)

    it("scopes metadata cursors by server, user, book, and type", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local all_key = plugin:metadataCursorKey("hash-scope", 70, 71)
        local rating_key = plugin:metadataCursorKey("hash-scope", 70, 71, "rating")
        local other_book_key = plugin:metadataCursorKey("hash-other", 70, 71)

        plugin.username = "other-reader"
        local other_user_key = plugin:metadataCursorKey("hash-scope", 70, 71)
        plugin.username = "reader"
        plugin.server_url = "http://other.example.com"
        local other_server_key = plugin:metadataCursorKey("hash-scope", 70, 71)

        assert.are_not.equal(all_key, rating_key)
        assert.are_not.equal(all_key, other_book_key)
        assert.are_not.equal(all_key, other_user_key)
        assert.are_not.equal(all_key, other_server_key)
    end)

    it("refuses nil metadata cursors", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local cursor_key = plugin:metadataCursorKey("hash-nil-cursor", 70, 71)

        assert.is_false(plugin:saveMetadataCursor("hash-nil-cursor", 70, 71, nil))
        assert.is_nil(plugin.db.settings[cursor_key])
        assert.is_nil(plugin:getMetadataCursor("hash-nil-cursor", 70, 71))
    end)

    it("refuses JSON-null function sentinels as metadata cursors", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local null_sentinel = function() end
        local cursor_key = plugin:metadataCursorKey("hash-function-cursor", 70, 71)

        assert.is_false(plugin:saveMetadataCursor("hash-function-cursor", 70, 71, null_sentinel))
        assert.is_nil(plugin.db.settings[cursor_key])
    end)

    it("ignores and deletes stored legacy function metadata cursors", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local cursor_key = plugin:metadataCursorKey("hash-legacy-function", 70, 71)
        plugin.db.settings[cursor_key] = "function: 0x79a56e3318"

        assert.is_nil(plugin:getMetadataCursor("hash-legacy-function", 70, 71))
        assert.is_nil(plugin.db.settings[cursor_key])
    end)

    it("refuses invalid arbitrary metadata cursor strings", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local cursor_key = plugin:metadataCursorKey("hash-invalid-cursor", 70, 71)
        plugin.db.settings[cursor_key] = "not-a-timestamp"

        assert.is_false(plugin:saveMetadataCursor("hash-invalid-cursor", 70, 71, "not-a-timestamp"))
        assert.is_nil(plugin:getMetadataCursor("hash-invalid-cursor", 70, 71))
        assert.is_nil(plugin.db.settings[cursor_key])
    end)

    it("omits null metadata cursors from pull requests and does not store them", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = nil,
                items = {},
            },
            code = 200,
        }

        local result = plugin:pullRemoteMetadataForContext({
            file_hash = "hash-null-cursor",
            book_id = 70,
            book_file_id = 71,
            file_format = "EPUB",
        }, true)

        assert.are.equal(0, result.failed)
        assert.is_nil(plugin.api.calls[1].cursor)
        assert.is_nil(plugin.db.settings[plugin:metadataCursorKey("hash-null-cursor", 70, 71)])
    end)

    it("resolves the open document before a stale session and uses currentHash before initialHash", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.file = "/books/open.epub"
        plugin.ui.document.currentHash = "current-open-hash"
        plugin.ui.document.initialHash = "initial-open-hash"
        plugin.current_session = {
            file_path = "/books/stale.epub",
            file_hash = "stale-hash",
            book_id = 1,
            book_file_id = 2,
        }
        plugin.db.book_cache_by_path["/books/open.epub"] = {
            file_path = "/books/open.epub",
            file_hash = "cached-open-hash",
            book_id = 70,
            book_file_id = 71,
        }

        local context = plugin:resolveMetadataPullContext()
        assert.are.equal("/books/open.epub", context.file_path)
        assert.are.equal("current-open-hash", context.file_hash)
        assert.are.equal("initial-open-hash", context.initial_hash)
        assert.are.equal(70, context.book_id)
        assert.are.equal(71, context.book_file_id)
    end)

    it("falls back to initialHash, cached IDs, and file-browser context", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui = {
            selected_file = "/books/browser.epub",
            doc_settings = newDocSettings(),
        }
        plugin.current_session = nil
        plugin.calculateBookHash = function()
            return nil
        end
        plugin.db.book_cache_by_path["/books/browser.epub"] = {
            file_path = "/books/browser.epub",
            initialHash = "initial-browser-hash",
            book_id = 80,
            book_file_id = 81,
        }
        plugin.resolveBookByFilePath = function()
            return {
                initialHash = "initial-browser-hash",
                book_id = 80,
                book_file_id = 81,
            }
        end

        local context = plugin:resolveMetadataPullContext()
        assert.are.equal("/books/browser.epub", context.file_path)
        assert.are.equal("initial-browser-hash", context.file_hash)
        assert.are.equal(80, context.book_id)
        assert.are.equal(81, context.book_file_id)
    end)

    it("does not call the backend when no book context exists", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui = {}
        plugin.current_session = nil

        local result = plugin:pullRemoteMetadataNow(false, 100)
        assert.are.equal("no_book_context", result.reason)
        assert.are.equal(0, #plugin.api.calls)
        local dialog = UIManager.getLastShown()
        assert.is_true(dialog.text:find("Please open a book first", 1, true) ~= nil)
    end)

    it("runs manual metadata pull in the background with staged progress", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-async-progress"
        plugin.api.next_async_metadata_polls = {
            {
                status = "running",
                details = { response_bytes = 128 },
            },
            {
                status = "done",
                response = { ok = true, items = {} },
                code = 200,
            },
        }

        local result = plugin:pullRemoteMetadataNow(false, 100)

        assert.is_true(result.pending, result.reason)
        assert.is_false(plugin._metadata_pull_running == true)
        local shown_texts = UIManager.getShownTexts()
        local joined = table.concat(shown_texts, "\n")
        assert.is_true(joined:find("Step 1 of 3", 1, true) ~= nil)
        assert.is_true(joined:find("Step 2 of 3", 1, true) ~= nil)
        assert.is_true(joined:find("Step 3 of 3", 1, true) ~= nil)
        assert.is_true(joined:find("KOReader will remain responsive", 1, true) ~= nil)
        assert.is_true(joined:find("No remote metadata for this book", 1, true) ~= nil)
    end)

    it("falls back safely to KOReader HTTP when curl and wget are unavailable", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-compatibility-pull"
        plugin.api.async_download_available = false

        local result = plugin:pullRemoteMetadataNow(false, 100)

        assert.is_true(result.pending, result.reason)
        assert.are.equal("compatibility_fallback", result.reason)
        assert.is_false(plugin._metadata_pull_running == true)
        local async_starts = 0
        local blocking_pulls = 0
        for _, call in ipairs(plugin.api.calls) do
            if call.name == "startAsyncMetadataPull" then
                async_starts = async_starts + 1
            elseif call.name == "pullMetadata" then
                blocking_pulls = blocking_pulls + 1
            end
        end
        assert.are.equal(0, async_starts)
        assert.are.equal(1, blocking_pulls)
        local joined = table.concat(UIManager.getShownTexts(), "\n")
        assert.is_true(joined:find("Using KOReader's built-in HTTP client", 1, true) ~= nil)
        assert.is_true(joined:find("UI may pause briefly", 1, true) ~= nil)
        assert.is_true(joined:find("No remote metadata for this book", 1, true) ~= nil)
    end)

    it("contains compatibility metadata pull exceptions without crashing the UI", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-compatibility-exception"
        plugin.api.next_async_metadata_start_error = "Background HTTP tools are unavailable"
        plugin.pullRemoteMetadataForContext = function()
            error("simulated compatibility failure")
        end

        local result = plugin:pullRemoteMetadataNow(false, 100)

        assert.is_true(result.pending, result.reason)
        assert.are.equal("compatibility_fallback", result.reason)
        assert.is_false(plugin._metadata_pull_running == true)
        local dialog = UIManager.getLastShown()
        assert.is_true(dialog.text:find("failed safely", 1, true) ~= nil)
    end)

    it("uses the compatibility fallback for any manual background start failure", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-background-start-failure"
        plugin.api.next_async_metadata_start_error = "Cannot allocate metadata pull temporary files"

        local result = plugin:pullRemoteMetadataNow(false, 100)

        assert.is_true(result.pending)
        assert.are.equal("compatibility_fallback", result.reason)
        local blocking_pulls = 0
        for _, call in ipairs(plugin.api.calls) do
            if call.name == "pullMetadata" then
                blocking_pulls = blocking_pulls + 1
            end
        end
        assert.are.equal(1, blocking_pulls)
    end)

    it("prevents a second manual metadata pull while one is running", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-async-duplicate"
        local scheduled = {}
        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, callback)
            scheduled[#scheduled + 1] = callback
        end

        local first = plugin:pullRemoteMetadataNow(false, 100)
        local second = plugin:pullRemoteMetadataNow(false, 100)

        UIManager.scheduleIn = original_schedule
        plugin._metadata_pull_running = false
        plugin._metadata_pull_handle = nil
        plugin:closeMetadataPullProgress()

        assert.is_true(first.pending, first.reason)
        assert.are.equal("already_running", second.reason)
        assert.are.equal(1, #scheduled)
        local starts = 0
        for _, call in ipairs(plugin.api.calls) do
            if call.name == "startAsyncMetadataPull" then
                starts = starts + 1
            end
        end
        assert.are.equal(1, starts)
    end)

    it("contains background metadata poll exceptions without crashing the UI", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-async-exception"
        plugin.api.pollAsyncMetadataPull = function()
            error("simulated poll failure")
        end

        local result = plugin:pullRemoteMetadataNow(false, 100)

        assert.is_true(result.pending, result.reason)
        assert.is_false(plugin._metadata_pull_running == true)
        local dialog = UIManager.getLastShown()
        assert.is_true(dialog.text:find("Server unreachable", 1, true) ~= nil)
    end)

    it("repairs earlier null markers only on imported bookmarks even on an empty pull", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local imported = { page = 251, grimmlink_source = "remote", note = "function: 0x789effb2d218", chapter = "function: 0x789effb2d218", datetime = "function: 0x789effb2d218" }
        local user_item = { page = 252, note = "function: 0x789effb2d218", datetime = "2026-01-01 00:00:00" }
        plugin.ui.doc_settings = newDocSettings({ annotations = { imported, user_item } })
        plugin.ui.annotation = { annotations = plugin.ui.doc_settings._store.annotations }
        local result = plugin:processMetadataPullResponse({ file_path = "/books/demo.epub", file_hash = "hash-repair", book_id = 70 }, { ok = true, items = {} }, 200, true)
        assert.are.equal(0, result.failed)
        assert.is_nil(imported.note)
        assert.is_nil(imported.chapter)
        assert.is_truthy(imported.datetime:match("^%d%d%d%d%-%d%d%-%d%d"))
        assert.are.equal("function: 0x789effb2d218", user_item.note)
    end)

    it("does not display JSON null functions as bookmark text or notes", function()
        local plugin = newPlugin()
        local json_null = function() end
        local entry = plugin:buildRemoteBookmarkEntry({ id = "remote", type = "bookmark", dedupeKey = "b-null" },
            { title = "Page 251", notes = json_null, chapter = json_null, page = 251 }, false)
        assert.are.equal("Page 251", entry.title)
        assert.is_nil(entry.notes)
        assert.is_nil(entry.chapter)
    end)

    it("reuses the Adapter identity when queueing an imported bookmark for an edit", function()
        local plugin = newPlugin()
        local key = plugin:buildMetadataDedupeKey("hash-bookmark", "bookmark", {
            datetime = "2026-11-12 20:00:00",
            page = 251,
            grimmlink_source = "remote",
            grimmlink_dedupe_key = "bookmark:25:812",
        })
        assert.are.equal("bookmark:25:812", key)
    end)

    it("adds a pulled EPUB bookmark to the open reader annotation list immediately", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local annotations = {}
        local doc_settings = newDocSettings({ annotations = annotations })
        local added = 0
        plugin.ui.doc_settings = doc_settings
        plugin.ui.annotation = {
            annotations = annotations,
            addItem = function(self, entry)
                self.annotations[#self.annotations + 1] = entry
                added = added + 1
                return #self.annotations
            end,
        }
        plugin.ui.handleEvent = function() end
        local context = { file_path = "/books/demo.epub", file_hash = "hash-epub-live", book_id = 70, file_format = "EPUB" }

        local result = plugin:processMetadataPullResponse(context, {
            ok = true,
            nextCursor = "2026-06-05T00:05:00Z",
            items = {{
                type = "bookmark",
                dedupeKey = "epub-bookmark-live",
                payload = { title = "Remote EPUB bookmark", location = { pos0 = "/body/chapter/3" } },
            }},
        }, 200, true, "bookmark")

        assert.are.equal(1, result.applied)
        assert.are.equal(1, added)
        assert.are.equal(1, #plugin.ui.annotation.annotations)
        assert.are.equal("/body/chapter/3", plugin.ui.annotation.annotations[1].page)
        assert.are.equal(plugin.ui.annotation.annotations, doc_settings._store.annotations)
        assert.is_true(doc_settings.flushed)
    end)

    it("does not consume an EPUB bookmark cursor when the Adapter cannot convert its CFI", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local doc_settings = newDocSettings({ annotations = {} })
        plugin.ui.doc_settings = doc_settings
        local context = { file_path = "/books/demo.epub", file_hash = "hash-epub-cfi-failed", book_id = 70 }

        local result = plugin:processMetadataPullResponse(context, {
            ok = true,
            nextCursor = "2026-06-05T00:06:00Z",
            items = {{
                type = "bookmark",
                dedupeKey = "epub-bookmark-cfi-failed",
                payload = {
                    page = 27,
                    cfi = "epubcfi(/6/8!/4/2:3)",
                    positionConversionError = "epub_cfi_to_xpointer_failed",
                },
            }},
        }, 200, true, "bookmark")

        assert.are.equal(1, result.failed)
        assert.are.equal(1, result.failed_reasons.epub_cfi_to_xpointer_failed)
        assert.is_false(result.cursor_saved)
        assert.are.equal(0, #doc_settings._store.annotations)
    end)

    it("falls back silently when an automatic background metadata request fails", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-auto-fallback"
        plugin.api.next_async_metadata_polls = {{ status = "failed", response = "background tools missing", details = { transport_error = true } }}
        UIManager.reset()
        plugin:syncPendingMetadata(true)
        local pulls = 0
        for _, call in ipairs(plugin.api.calls) do
            if call.name == "pullMetadata" then pulls = pulls + 1 end
        end
        assert.are.equal(1, pulls)
        assert.are.equal(0, #UIManager.getShownTexts())
    end)

    it("uses a silent background pull when pending metadata is empty", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.document.currentHash = "hash-auto-background"

        local synced, failed = plugin:syncPendingMetadata(true)

        assert.are.equal(0, synced)
        assert.are.equal(0, failed)
        local async_starts = 0
        local blocking_pulls = 0
        for _, call in ipairs(plugin.api.calls) do
            if call.name == "startAsyncMetadataPull" then
                async_starts = async_starts + 1
            elseif call.name == "pullMetadata" then
                blocking_pulls = blocking_pulls + 1
            end
        end
        assert.are.equal(1, async_starts)
        assert.are.equal(0, blocking_pulls)
        assert.are.equal(0, #UIManager.getShownTexts())
    end)

    it("contains synchronous metadata request exceptions", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.api.pullMetadata = function()
            error("simulated socket failure")
        end

        local result = plugin:pullRemoteMetadataForContext({
            file_path = "/books/demo.epub",
            file_hash = "hash-sync-exception",
            book_id = 70,
        }, true, 100)

        assert.are.equal(1, result.failed)
        assert.are.equal("request_failed", result.reason)
    end)

    it("pulls and deduplicates rating, annotation, and bookmark metadata", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local doc_settings = newDocSettings({
            summary = {},
            annotations = {},
        })
        plugin.ui.document.file = "/books/demo.epub"
        plugin.ui.doc_settings = doc_settings
        local items = {
            {
                id = "rating-1",
                type = "rating",
                dedupeKey = "rating-dedupe",
                deviceId = "other-device",
                payload = { value = 8, scale = 10 },
            },
            {
                id = "annotation-1",
                type = "annotation",
                dedupeKey = "annotation-dedupe",
                deviceId = "other-device",
                payload = { text = "Remote highlight", pos0 = "xp-1", pos1 = "xp-2" },
            },
            {
                id = "bookmark-1",
                type = "bookmark",
                dedupeKey = "bookmark-dedupe",
                deviceId = "other-device",
                payload = { title = "Remote bookmark", page = 12 },
            },
            {
                id = "read-status-1",
                type = "read_status",
                dedupeKey = "status-dedupe",
                payload = { status = "READ" },
            },
        }
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = "2026-06-05T00:01:00Z",
                items = items,
            },
            code = 200,
        }
        local context = {
            file_path = "/books/demo.epub",
            file_hash = "hash-pull-e2e",
            book_id = 70,
            book_file_id = 71,
        }

        local first = plugin:pullRemoteMetadataForContext(context, false, 100)
        assert.are.equal(3, first.applied)
        assert.are.equal(1, first.skipped)
        assert.are.equal(0, first.failed)
        assert.is_true(first.cursor_saved)
        assert.are.equal(4, doc_settings._store.summary.rating)
        assert.are.equal(2, #doc_settings._store.annotations)
        assert.are.equal(
            "2026-06-05T00:01:00Z",
            plugin.db.settings[plugin:metadataCursorKey("hash-pull-e2e", 70, 71)]
        )

        plugin.api.next_metadata_pull.response.nextCursor = "2026-06-05T00:02:00Z"
        local second = plugin:pullRemoteMetadataForContext(context, true, 100)
        assert.are.equal(0, second.applied)
        assert.are.equal(4, second.skipped)
        assert.are.equal(0, second.failed)
        assert.are.equal(2, #doc_settings._store.annotations)
    end)

    it("does not duplicate a pulled bookmark already present at the same page", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        installPdfBookmarkUi(plugin, { 42 })
        plugin.ui.doc_settings = newDocSettings({
            annotations = {
                {
                    page = 42,
                    pageno = 42,
                    title = "Local bookmark",
                },
            },
        })
        plugin.ui.document.file = "/books/demo.pdf"
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = "2026-06-14T12:30:00Z",
                items = {
                    {
                        id = "grimmory-bookmark:17",
                        type = "bookmark",
                        dedupeKey = "grimmory-bookmark:17:2",
                        device = "Grimmory Web",
                        payload = {
                            title = "Local bookmark",
                            page = 42,
                            location = { pageno = 42 },
                        },
                    },
                },
            },
            code = 200,
        }

        local result = plugin:pullRemoteMetadataForContext({
            file_path = "/books/demo.pdf",
            file_hash = "hash-existing-bookmark",
            book_id = 70,
            book_file_id = 71,
        }, true, 100)

        assert.are.equal(0, result.applied)
        assert.are.equal(1, result.skipped)
        assert.are.equal(0, result.failed)
        assert.are.equal(1, result.skipped_reasons.already_visible_page)
        assert.are.same({ 42 }, result.remote_web_pages)
        assert.are.same({ 42 }, result.visible_local_pages)
        assert.are.same({}, result.missing_web_pages)
        assert.are.same({ 42 }, result.skipped_duplicate_pages)
        assert.are.equal(1, #plugin.ui.doc_settings._store.annotations)
    end)

    it("applies missing PDF web bookmark pages despite applied history and hidden doc settings", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local local_pages = { 60, 62, 64, 65, 66, 67, 70, 72, 74, 76 }
        local web_pages = { 60, 62, 64, 65, 66, 67, 69, 70, 72, 74, 76, 78 }
        local live_annotations = installPdfBookmarkUi(plugin, local_pages)
        plugin.ui.document.file = "/books/demo.pdf"
        plugin.ui.doc_settings = newDocSettings({
            annotations = {
                {
                    page = 69,
                    pageno = 69,
                    grimmlink_dedupe_key = "grimmory-bookmark:69",
                },
                {
                    page = 78,
                    pageno = 78,
                    grimmlink_dedupe_key = "grimmory-bookmark:78",
                },
            },
        })

        local items = {}
        for _, page in ipairs(web_pages) do
            items[#items + 1] = {
                id = "grimmory-bookmark:" .. tostring(page),
                type = "bookmark",
                dedupeKey = "grimmory-bookmark:" .. tostring(page),
                device = "Grimmory Web",
                deviceId = nil,
                payload = {
                    title = "Page " .. tostring(page),
                    page = page,
                    location = { pageno = page },
                    source = "grimmory-web",
                },
            }
        end
        for _, page in ipairs({ 69, 78 }) do
            plugin.db:markRemoteMetadataItemApplied({
                file_hash = "hash-pdf-web-bookmarks",
                item_type = "bookmark",
                dedupe_key = "grimmory-bookmark:" .. tostring(page),
                remote_id = "grimmory-bookmark:" .. tostring(page),
                status = "bookmark_applied",
            })
        end
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = "2026-06-15T00:00:57Z",
                items = items,
            },
            code = 200,
        }
        local context = {
            file_path = "/books/demo.pdf",
            file_hash = "hash-pdf-web-bookmarks",
            book_id = 1,
            file_format = "PDF",
        }

        local first = plugin:pullRemoteMetadataForContext(context, true, 100, "bookmark")

        assert.are.equal(2, first.applied)
        assert.are.equal(10, first.skipped)
        assert.are.equal(0, first.failed)
        assert.are.same(web_pages, first.remote_web_pages)
        assert.are.same(local_pages, first.visible_local_pages)
        assert.are.same({ 69, 78 }, first.missing_web_pages)
        assert.are.same({ 69, 78 }, first.applied_pages)
        assert.are.same(local_pages, first.skipped_duplicate_pages)
        assert.are.same({}, first.failed_pages)
        assert.are.equal(12, #live_annotations)
        assert.are.equal(live_annotations, plugin.ui.doc_settings._store.annotations)

        local added_pages = {}
        for _, item in ipairs(live_annotations) do
            if item.page == 69 or item.page == 78 then
                added_pages[item.page] = item
            end
        end
        assert.are.equal("number", type(added_pages[69].page))
        assert.are.equal(69, added_pages[69].pageno)
        assert.is_nil(added_pages[69].pos0)
        assert.is_nil(added_pages[69].pos1)
        assert.is_nil(added_pages[69].location)
        assert.is_nil(added_pages[69].drawer)
        assert.are.equal("number", type(added_pages[78].page))
        assert.are.equal(78, added_pages[78].pageno)

        plugin.api.next_metadata_pull.response.nextCursor = "2026-06-15T00:01:57Z"
        local second = plugin:pullRemoteMetadataForContext(context, true, 100, "bookmark")

        assert.are.equal(0, second.applied)
        assert.are.equal(12, second.skipped)
        assert.are.equal(0, second.failed)
        assert.are.same(web_pages, second.visible_local_pages)
        assert.are.same({}, second.missing_web_pages)
        assert.are.same({}, second.applied_pages)
        assert.are.same(web_pages, second.skipped_duplicate_pages)
        assert.are.equal(12, #live_annotations)
    end)

    it("applies good metadata items without advancing the cursor past a failed item", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = "2026-06-05T00:03:00Z",
                items = {
                    {
                        id = "bad-rating",
                        type = "rating",
                        dedupeKey = "bad-rating",
                        payload = { value = 99, scale = 10 },
                    },
                    {
                        id = "good-bookmark",
                        type = "bookmark",
                        dedupeKey = "good-bookmark",
                        payload = { title = "Good bookmark", page = 2 },
                    },
                },
            },
            code = 200,
        }
        local context = {
            file_path = "/books/demo.epub",
            file_hash = "hash-partial-failure",
            book_id = 70,
            book_file_id = 71,
        }

        local result = plugin:pullRemoteMetadataForContext(context, true, 100)
        assert.are.equal(1, result.applied)
        assert.are.equal(1, result.failed)
        assert.are.equal(1, result.failed_reasons.invalid_rating)
        assert.is_false(result.cursor_saved)
        assert.is_nil(plugin.db.settings[plugin:metadataCursorKey("hash-partial-failure", 70, 71)])
        assert.are.equal(1, #plugin.ui.doc_settings._store.annotations)
    end)

    it("does not use the open book path for a different unmapped book", function()
        local plugin = newPlugin()
        plugin.getMetadataExtractionContext = function() return { file_hash = "open-hash", book_id = 1, file_path = "/books/open.epub" } end
        assert.is_nil(plugin:getMetadataFilePathForIdentity("other-hash", 2))
    end)

    it("does not acknowledge pulled metadata if saving the book settings fails", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local doc = newDocSettings({ annotations = {} })
        doc.flush = function() error("storage unavailable") end
        plugin.ui.doc_settings = doc
        local context = { file_path = "/books/demo.epub", file_hash = "hash-flush", book_id = 70 }
        local result = plugin:processMetadataPullResponse(context, { ok = true, nextCursor = "2026-06-05T00:04:00Z", items = {{
            type = "bookmark", dedupeKey = "bookmark-flush", payload = { page = 9 }
        }} }, 200, true)
        assert.is_true(result.failed > 0)
        assert.is_false(result.cursor_saved)
        assert.is_false(plugin.db:isRemoteMetadataItemApplied("hash-flush", "bookmark", "bookmark-flush"))
    end)

    it("clears the local rating and exact rating state when Grimmory resets it", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.doc_settings = newDocSettings({ summary = { rating = 4 }, grimmlink_rating_state = { value = 7, scale = 10, summary_rating = 4 } })
        local result = plugin:processMetadataPullResponse({ file_path = "/books/demo.epub", file_hash = "hash-reset", book_id = 70 }, {
            ok = true, nextCursor = "2026-06-05T00:04:00Z", items = {{
                type = "rating", dedupeKey = "rating-reset", payload = { value = 0, scale = 10, reset = true }
            }}
        }, 200, true)
        assert.are.equal(0, result.failed)
        assert.is_nil(plugin.ui.doc_settings._store.summary.rating)
        assert.is_nil(plugin.ui.doc_settings._store.grimmlink_rating_state)
    end)

    it("removes the matching remote bookmark without touching unrelated entries", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.doc_settings = newDocSettings({ annotations = {
            { page = "2", grimmlink_dedupe_key = "deleted-bookmark", grimmlink_remote_type = "bookmark" },
            { page = "3", grimmlink_dedupe_key = "other-bookmark", grimmlink_remote_type = "bookmark" },
        } })
        local result = plugin:processMetadataPullResponse({ file_path = "/books/demo.epub", file_hash = "hash-delete", book_id = 70 }, {
            ok = true, nextCursor = "2026-06-05T00:04:00Z", items = {{
                type = "bookmark", dedupeKey = "deleted-bookmark", payload = { deleted = true }
            }}
        }, 200, true)
        assert.are.equal(0, result.failed)
        assert.is_true(result.cursor_saved)
        assert.are.equal(1, #plugin.ui.doc_settings._store.annotations)
        assert.are.equal("other-bookmark", plugin.ui.doc_settings._store.annotations[1].grimmlink_dedupe_key)
    end)

    it("removes an open book's matching local bookmark through KOReader and tolerates a retry", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local local_item = { page = "7", datetime = "2026-06-01T00:00:00Z" }
        local items = { local_item, { page = "8", datetime = "2026-06-01T00:00:00Z" } }
        plugin.ui.doc_settings = newDocSettings({ annotations = items })
        plugin.ui.annotation = { annotations = items }
        local removed = 0
        plugin.ui.bookmark = { removeItem = function(_, entry, index)
            assert.are.equal(local_item, entry)
            table.remove(items, index)
            removed = removed + 1
        end }
        local key = plugin:buildMetadataDedupeKey("hash-live", "bookmark", local_item)
        local context = { file_path = "/books/demo.epub", file_hash = "hash-live", book_id = 70 }
        local pull = { ok = true, nextCursor = "2026-06-05T00:04:00Z", items = {
            { type = "bookmark", dedupeKey = key, payload = { deleted = true } }
        } }
        local result = plugin:processMetadataPullResponse(context, pull, 200, true)
        assert.are.equal(0, result.failed)
        assert.are.equal(1, removed)
        assert.are.equal("8", items[1].page)
        local retry = plugin:processMetadataPullResponse(context, pull, 200, true)
        assert.are.equal(0, retry.failed)
        assert.are.equal(1, removed)
    end)

    it("removes an annotation by its remote identity without removing other notes", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.doc_settings = newDocSettings({ annotations = {
            { pos0 = "a", pos1 = "b", grimmlink_dedupe_key = "note-a", grimmlink_remote_type = "annotation" },
            { pos0 = "c", pos1 = "d", grimmlink_dedupe_key = "note-b", grimmlink_remote_type = "annotation" },
        } })
        local result = plugin:processMetadataPullResponse({ file_path = "/books/demo.epub", file_hash = "hash-notes", book_id = 70 }, {
            ok = true, nextCursor = "2026-06-05T00:04:00Z", items = {
                { type = "annotation", dedupeKey = "note-a", payload = { deleted = true } }
            }
        }, 200, true)
        assert.are.equal(0, result.failed)
        assert.are.equal("note-b", plugin.ui.doc_settings._store.annotations[1].grimmlink_dedupe_key)
        assert.are.equal(1, #plugin.ui.doc_settings._store.annotations)
    end)

    it("applies a bookmark again when the same remote identity is recreated after deletion", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.ui.doc_settings = newDocSettings({ annotations = {
            { page = "7", grimmlink_dedupe_key = "recreated-bookmark", grimmlink_remote_type = "bookmark" },
        } })
        local context = { file_path = "/books/demo.epub", file_hash = "hash-recreate", book_id = 70 }
        local deleted = { type = "bookmark", dedupeKey = "recreated-bookmark", payload = { deleted = true } }
        assert.are.equal(0, plugin:applyPulledMetadataItems(context, { deleted }).failed)
        local recreated = { type = "bookmark", dedupeKey = "recreated-bookmark", payload = { page = 7 } }
        local result = plugin:applyPulledMetadataItems(context, { recreated })
        assert.are.equal(1, result.applied)
        assert.are.equal(1, #plugin.ui.doc_settings._store.annotations)
    end)

    it("preserves Adapter pagination cursors for the next metadata pull", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local cursor = "m1.eyJ2IjoxfQ"
        assert.is_true(plugin:saveMetadataCursor("hash-page", 70, nil, cursor))
        assert.are.equal(cursor, plugin:getMetadataCursor("hash-page", 70, nil))
    end)

    it("keeps disabled metadata available for a later pull after re-enabling it", function()
        local plugin = newPlugin({
            metadata_sync_enabled = true,
            annotations_sync_enabled = false,
        })
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        plugin.api.next_metadata_pull = {
            success = true,
            response = {
                ok = true,
                nextCursor = "2026-06-05T00:04:00Z",
                items = {
                    {
                        id = "annotation-disabled",
                        type = "annotation",
                        dedupeKey = "annotation-disabled",
                        payload = { text = "Skipped", pos0 = "xp-1", pos1 = "xp-2" },
                    },
                },
            },
            code = 200,
        }

        local result = plugin:pullRemoteMetadataForContext({
            file_path = "/books/demo.epub",
            file_hash = "hash-disabled",
            book_id = 70,
        }, true, 100, "annotation")
        assert.are.equal(0, result.applied)
        assert.are.equal(1, result.skipped)
        assert.are.equal(0, result.failed)
        assert.are.equal(1, result.skipped_reasons.annotation_disabled)
        assert.is_false(result.cursor_saved)
        plugin.annotations_sync_enabled = true
        local second = plugin:pullRemoteMetadataForContext({ file_path = "/books/demo.epub", file_hash = "hash-disabled", book_id = 70 }, true, 100, "annotation")
        assert.are.equal(1, second.applied)
    end)

    local metadata_pull_error_cases = {
        {
            name = "authentication failures",
            response = { success = false, response = "Unauthorized", code = 401 },
            expected = "Authentication failed",
        },
        {
            name = "wrong server URLs",
            response = { success = false, response = "Not Found", code = 404 },
            expected = "Server URL or metadata endpoint not found",
        },
        {
            name = "unreachable servers",
            response = { success = false, response = "connection refused", code = nil },
            expected = "Server unreachable",
        },
        {
            name = "forbidden books",
            response = { success = false, response = "Forbidden", code = 403 },
            expected = "Book not found or forbidden",
        },
        {
            name = "malformed responses",
            response = { success = false, response = "Malformed response", code = 200 },
            expected = "Malformed response from Grimmory",
        },
    }
    for _, case in ipairs(metadata_pull_error_cases) do
        it("shows a clear message for " .. case.name, function()
            local plugin = newPlugin({ metadata_sync_enabled = true })
            plugin.api.next_metadata_pull = case.response

            local result = plugin:pullRemoteMetadataForContext({
                file_path = "/books/demo.epub",
                file_hash = "hash-error",
                book_id = 70,
            }, false, 100)

            assert.are.equal(1, result.failed)
            local dialog = UIManager.getLastShown()
            assert.is_true(dialog.text:find(case.expected, 1, true) ~= nil)
        end)
    end

    it("reports an empty metadata pull clearly", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.api.next_metadata_pull = {
            success = true,
            response = { ok = true, items = {} },
            code = 200,
        }

        local result = plugin:pullRemoteMetadataForContext({
            file_path = "/books/demo.epub",
            file_hash = "hash-empty",
            book_id = 70,
        }, false, 100)
        assert.are.equal(0, result.pulled)
        local dialog = UIManager.getLastShown()
        assert.is_true(dialog.text:find("No remote metadata for this book", 1, true) ~= nil)
    end)

    it("queues a rating again when the user returns to a previously used score", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local context = { file_hash = "hash-rating-change", file_path = "/books/demo.epub", book_id = 70 }
        local first = { file_hash = context.file_hash, item_type = "rating", dedupe_key = "hash-rating-change:rating:7" }
        local second = { file_hash = context.file_hash, item_type = "rating", dedupe_key = "hash-rating-change:rating:8" }
        plugin:markMetadataRowSynced(first)
        plugin:markMetadataRowSynced(second)
        local result = plugin:queueMetadataFromContext(context, { rating = { raw = 4, value = 7, scale = 10, normalized = 7 } }, "test")
        assert.are.equal(1, result.queued)
    end)

    it("sends only the newest queued rating and clears older ratings after success", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.db.pending_metadata_items = {
            { id = 1, file_hash = "hash-ratings", book_id = 70, item_type = "rating", dedupe_key = "old-rating", payload_json = json.encode({ rating = 4, ratingScale = 10 }) },
            { id = 2, file_hash = "hash-ratings", book_id = 70, item_type = "rating", dedupe_key = "new-rating", payload_json = json.encode({ rating = 8, ratingScale = 10 }) },
        }
        plugin.api.next_metadata_batch = { success = true, code = 200, response = {
            push = { results = { rating = { dedupeKey = "new-rating", status = "synced" } } },
            pull = { ok = true, items = {} },
        } }
        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(0, failed)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
        local call = plugin.api.calls[#plugin.api.calls]
        assert.are.equal(8, call.payload.rating.value)
        assert.is_true(synced >= 1)
    end)

    it("retains the PDF format when queueing bookmarks for metadata sync", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local queued = plugin:queueMetadataFromContext({ file_path = "/books/demo.pdf", file_hash = "hash-pdf", book_id = 70 },
            { bookmarks = {{ page = 7, datetime = "2026-06-01T00:00:00Z" }} }, "test")
        assert.are.equal(1, queued.queued)
        local payload = json.decode(plugin.db.pending_metadata_items[1].payload_json)
        assert.are.equal("PDF", payload.fileFormat)
    end)

    it("acknowledges rating, annotation and bookmark results from one Adapter batch", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.db.pending_metadata_items = {
            { id = 1, file_hash = "hash-batch", book_id = 70, item_type = "rating", dedupe_key = "rating-batch", payload_json = json.encode({ rating = 7, ratingScale = 10 }) },
            { id = 2, file_hash = "hash-batch", book_id = 70, item_type = "annotation", dedupe_key = "annotation-batch", payload_json = json.encode({ text = "highlight", pos0 = "xp-a", pos1 = "xp-b" }) },
            { id = 3, file_hash = "hash-batch", book_id = 70, item_type = "bookmark", dedupe_key = "bookmark-batch", payload_json = json.encode({ page = 8 }) },
        }
        plugin.api.next_metadata_batch = { success = true, code = 200, response = { results = {}, push = { results = {
            rating = { dedupeKey = "rating-batch", status = "SUCCESS", id = "rating-70" },
            annotations = {{ dedupeKey = "annotation-batch", status = "SUCCESS", id = "ann-1" }},
            bookmarks = {{ dedupeKey = "bookmark-batch", status = "SUCCESS", id = "bm-2" }},
        } }, pull = { ok = true, items = {} } } }
        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(3, synced)
        assert.are.equal(0, failed)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
    end)

    it("accepts Adapter batch push results when its top-level results array is empty", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.db.pending_metadata_items = {{ id = 1, file_hash = "hash-v2", book_id = 70,
            item_type = "bookmark", dedupe_key = "bookmark-v2",
            payload_json = json.encode({ page = 2 }), retry_count = 0 }}
        plugin.api.next_metadata_batch = { success = true, code = 200, response = {
            results = {}, push = { results = { bookmarks = {{ dedupeKey = "bookmark-v2", status = "synced" }} } },
            pull = { ok = true, items = {} },
        } }
        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(1, synced)
        assert.are.equal(0, failed)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
    end)

    it("does not advance the batch pull cursor when local metadata cannot be applied", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        plugin.db.pending_metadata_items = {{ id = 1, file_hash = "hash-unavailable", book_id = 70,
            book_file_id = 71, item_type = "bookmark", dedupe_key = "local-bookmark",
            payload_json = json.encode({ page = 2 }), retry_count = 0 }}
        local cursor_key = plugin:metadataCursorKey("hash-unavailable", 70, 71)
        plugin.db.settings[cursor_key] = "2026-06-05T00:00:00Z"
        plugin.api.next_metadata_batch = { success = true, code = 200, response = {
            results = { bookmarks = {{ dedupeKey = "local-bookmark", status = "synced" }} },
            pull = { ok = true, nextCursor = "2026-06-05T00:03:00Z", items = {{
                type = "bookmark", dedupeKey = "remote-bookmark", payload = { page = 4 }
            }} },
        } }
        plugin.applyPulledMetadataItems = function() return { failed = 1, reason = "doc_settings_unavailable" } end
        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(1, synced)
        assert.are.equal(1, failed)
        assert.are.equal("2026-06-05T00:00:00Z", plugin.db.settings[cursor_key])
    end)

    it("keeps failed metadata rows pending with retry increment", function()
        local plugin = newPlugin({
            metadata_sync_enabled = true,
        })
        plugin.db.pending_metadata_items = {
            {
                id = 1,
                file_hash = "hash-meta-retry",
                book_id = 70,
                book_file_id = 71,
                item_type = "annotation",
                dedupe_key = "a-retry",
                payload_json = json.encode({ text = "Highlight", pos0 = "xp-1" }),
                retry_count = 0,
            },
        }
        local cursor_key = plugin:metadataCursorKey("hash-meta-retry", 70, 71)
        plugin.db.settings[cursor_key] = "2026-06-05T00:00:00Z"
        plugin.api.next_metadata_batch = {
            success = false,
            response = "HTTP 500",
            code = 500,
        }

        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(0, synced)
        assert.are.equal(1, failed)
        assert.are.equal(1, #plugin.db.pending_metadata_items)
        assert.are.equal(1, plugin.db.pending_metadata_items[1].retry_count)
        assert.are.equal("2026-06-05T00:00:00Z", plugin.db.settings[cursor_key])
    end)

    it("does not mark a note edited during upload as synced or consume its pull cursor",function()
        local p=newPlugin({metadata_sync_enabled=true})
        local row={id=1,file_hash="note",book_id=7,item_type="annotation",dedupe_key="a",
            payload_json=json.encode({text="highlight",note="first",page=4}),retry_count=0}
        p.db.pending_metadata_items={row}
        p.db.pendingMetadataPayload=function(_,hash,kind,key)
            assert.are.same({"note","annotation","a"},{hash,kind,key})
            return p.db.pending_metadata_items[1].payload_json
        end
        local cursor=p:metadataCursorKey("note",7,nil,"all")
        p.api.submitMetadataBatch=function()
            p.db.pending_metadata_items={{id=1,file_hash="note",book_id=7,item_type="annotation",dedupe_key="a",
                payload_json=json.encode({text="highlight",note="later",page=4}),retry_count=0}}
            return true,{results={annotations={{status="success",dedupeKey="a"}}},
                pull={ok=true,nextCursor="2026-12-01T12:00:00Z",items={}}},200
        end
        local synced,failed=p:syncPendingMetadata(true,10,true,p.api)
        assert.are.same({0,0},{synced,failed})
        assert.are.equal("later",json.decode(p.db.pending_metadata_items[1].payload_json).note)
        assert.is_nil(p.db.settings[cursor])
        assert.is_false(p.db:isMetadataItemSynced("note","annotation","a"))
    end)

    it("drops invalid metadata rows but retains unconfirmed edits after the retry limit", function()
        local plugin = newPlugin({
            metadata_sync_enabled = true,
            metadata_retry_max = 1,
        })
        plugin.db.pending_metadata_items = {
            {
                id = 1,
                file_hash = "hash-meta-invalid",
                book_id = 70,
                book_file_id = 71,
                item_type = "annotation",
                dedupe_key = "a-invalid",
                payload_json = json.encode({ text = "Highlight", pos0 = "xp-1" }),
                retry_count = 0,
            },
            {
                id = 2,
                file_hash = "hash-meta-drop",
                book_id = 70,
                book_file_id = 71,
                item_type = "bookmark",
                dedupe_key = "b-drop",
                payload_json = json.encode({ title = "Bookmark", page = "1" }),
                retry_count = 1,
            },
        }
        plugin.api.next_metadata_batch = {
            success = true,
            response = {
                ok = false,
                results = {
                    annotations = { { dedupeKey = "a-invalid", itemType = "annotation", status = "invalid", error = "invalid_payload" } },
                    bookmarks = { { dedupeKey = "b-drop", itemType = "bookmark", status = "failed", error = "server_error" } },
                },
            },
            code = 200,
        }

        local synced, failed = plugin:syncPendingMetadata(true)
        assert.are.equal(0, synced)
        assert.are.equal(2, failed)
        assert.are.equal(1, #plugin.db.pending_metadata_items)
        assert.are.equal("b-drop", plugin.db.pending_metadata_items[1].dedupe_key)
    end)

    it("skips close auto sync/session/metadata when tracking is disabled for the book", function()
        local plugin = newPlugin()
        plugin.db:setTrackingEnabled("hash-track-off", "/books/demo.epub", false)
        plugin.extractMetadataForContext = function()
            return {
                rating = { raw = 5, normalized = 10 },
                highlights = { { text = "h1", pos0 = "p1" } },
                bookmarks = { { page = "1" } },
                counts = {
                    rating_present = true,
                    highlights_count = 1,
                    notes_count = 0,
                    bookmarks_count = 1,
                },
            }
        end
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-track-off",
            book_id = 70,
            book_file_id = 71,
            start_time = os.time() - 120,
            start_snapshot = {
                percentage = 4,
                currentPage = 4,
                totalPages = 100,
                location = "/4",
            },
            book_type = "EPUB",
            tracking_enabled = false,
        }

        plugin:endSession({ reason = "close" })
        assert.are.equal(0, #plugin.db.pending_progress)
        assert.are.equal(0, #plugin.db.pending_sessions)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
    end)

    it("exports debug info with redacted secrets", function()
        local plugin = newPlugin()
        plugin.password = "super-secret-password"
        plugin.server_url = "http://192.168.1.100:6060"
        plugin.remote_url = "https://example.com"
        plugin.home_ssid = "MyHomeWiFi"
        NetworkMgr.getCurrentNetwork = function()
            return { ssid = "CoffeeShop" }
        end
        plugin.file_logger = {
            getLogPath = function()
                return "/tmp/grimmlink.log"
            end,
        }

        plugin:exportDebugInfo()
        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.is_true(type(dialog.text) == "string")
        assert.is_true(dialog.text:find("GrimmLink Debug Info", 1, true) ~= nil)
        assert.is_true(dialog.text:find("super-secret-password", 1, true) == nil)
        assert.is_true(dialog.text:find("username: re...", 1, true) ~= nil)
        assert.is_true(dialog.text:find("active_url_source:", 1, true) ~= nil)
        assert.is_true(dialog.text:find("last_connection_error_category:", 1, true) ~= nil)
    end)

    it("executes whitelisted device debug commands and returns structured results", function()
        local plugin = newPlugin()
        plugin.active_url_source = "local"
        plugin.getQueueSummaryCounters = function()
            return {
                pending_progress = 1,
                pending_sessions = 2,
                pending_metadata = 3,
                pending_shelf_removals = 4,
            }
        end

        local ping_result = plugin:executeDeviceDebugCommand({
            command = "ping",
            request_id = "req-1",
        })
        assert.is_true(ping_result.success)
        assert.are.equal("req-1", ping_result.request_id)
        assert.are.equal("local", ping_result.active_url_source)
        assert.are.equal(1, ping_result.queue.pending_progress)

        local context_result = plugin:executeDeviceDebugCommand({
            command = "current_context",
        })
        assert.is_true(context_result.success)
        assert.are.equal("/books/demo.epub", context_result.context.file_path)

        local unknown_result = plugin:executeDeviceDebugCommand({
            command = "not_real",
        })
        assert.is_false(unknown_result.success)
        assert.are.equal("unknown command", unknown_result.error)
    end)

    it("processes a device debug command file and writes a result file", function()
        local plugin = newPlugin()
        local written_path = nil
        local written_payload = nil
        local deleted_path = nil
        plugin.readJsonFile = function(_, path)
            assert.are.equal("/tmp/grimmlink-device-command.json", path)
            return {
                command = "queue_summary",
                request_id = "dev-1",
            }
        end
        plugin.writeJsonFile = function(_, path, payload)
            written_path = path
            written_payload = payload
            return true
        end
        plugin.deleteFile = function(_, path)
            deleted_path = path
            return true
        end

        local result, err = plugin:processDeviceDebugCommandFile("init")
        assert.is_nil(err)
        assert.is_true(result.success)
        assert.are.equal("/tmp/grimmlink-device-result.json", written_path)
        assert.are.equal("queue_summary", written_payload.command)
        assert.are.equal("init", written_payload.trigger)
        assert.are.equal("/tmp/grimmlink-device-command.json", deleted_path)
    end)

    it("builds a settings backup payload from current plugin settings", function()
        local plugin = newPlugin({
            remote_url = "https://example.com",
            local_url_nickname = "Home API",
            metadata_sync_enabled = true,
            first_run_setup_completed = true,
        })

        local payload = plugin:buildSettingsBackupPayload()

        assert.are.equal(1, payload.schemaVersion)
        assert.are.equal("GrimmLink", payload.plugin)
        assert.are.equal("http://example.com", payload.settings.server_url)
        assert.are.equal("https://example.com", payload.settings.remote_url)
        assert.are.equal("Home API", payload.settings.local_url_nickname)
        assert.are.equal(true, payload.settings.metadata_sync_enabled)
        assert.are.equal(true, payload.settings.first_run_setup_completed)
    end)

    it("uses the KOReader settings backup folder as the default export and restore path", function()
        local plugin = newPlugin()

        assert.are.equal(
            "/tmp/Grimmlink-setting-backup",
            plugin:getSettingsBackupDirectory()
        )
        assert.are.equal(
            "/tmp/Grimmlink-setting-backup/grimmlink-settings-backup.json",
            plugin:getSettingsBackupPath()
        )
    end)

    it("uses a dedicated KOReader diagnostics folder and redacts sensitive values in the bundle", function()
        local plugin = newPlugin({
            remote_url = "https://grimmory.example.com",
            home_ssid = "HomeWifi",
            current_session = {
                file_path = "/books/demo.epub",
                file_hash = "hash-1234567890",
                book_id = 44,
                book_file_id = 55,
            },
        })
        plugin.file_logger = {
            getLogPath = function()
                return "/tmp/grimmlink.log"
            end,
        }
        NetworkMgr.getCurrentNetwork = function()
            return { ssid = "CafeWifi" }
        end
        plugin.db.pending_progress = {
            { id = 1, file_hash = "hash-1234567890", kind = "native" },
        }
        plugin.db.pending_sessions = {
            { id = 1, bookHash = "hash-1234567890" },
        }
        plugin.db.pending_metadata_items = {
            { id = 1, file_hash = "hash-1234567890", item_type = "rating", dedupe_key = "r1" },
        }

        assert.are.equal("/tmp/Grimmlink-diagnostics", plugin:getLocalDiagnosticsBundleDirectory())
        assert.are.equal(
            "/tmp/Grimmlink-diagnostics/grimmlink-diagnostics-bundle.json",
            plugin:getLocalDiagnosticsBundlePath()
        )

        local bundle = plugin:buildLocalDiagnosticsBundle()

        assert.are.equal(1, bundle.schemaVersion)
        assert.are.equal("GrimmLink", bundle.plugin)
        assert.are.equal("(redacted)", bundle.settings.password)
        assert.are.equal("re...", bundle.settings.username)
        assert.is_true(type(bundle.connection.home_ssid) == "string" and bundle.connection.home_ssid ~= "HomeWifi")
        assert.is_true(type(bundle.connection.current_ssid) == "string" and bundle.connection.current_ssid ~= "CafeWifi")
        assert.are.equal(1, bundle.database.pending_progress)
        assert.are.equal(1, bundle.database.pending_sessions)
        assert.are.equal(1, bundle.database.pending_metadata)
        assert.are.equal("/tmp/grimmlink.log", bundle.files.log_path)
    end)

    it("applies a settings backup payload and marks setup complete", function()
        local plugin = newPlugin({
            server_url = "",
            username = "",
            password = "",
            first_run_setup_completed = false,
        })

        local ok, restored = plugin:applySettingsBackupPayload({
            settings = {
                server_url = "http://192.168.1.55:6060",
                username = "new-reader",
                password = "new-secret",
                device_name = "Kindle PW5",
                e_reader_friendly_mode = true,
            },
        })

        assert.is_true(ok)
        assert.are.equal(5, restored)
        assert.are.equal("http://192.168.1.55:6060", plugin.server_url)
        assert.are.equal("new-reader", plugin.username)
        assert.are.equal("new-secret", plugin.password)
        assert.are.equal("Kindle PW5", plugin.device_name)
        assert.are.equal(true, plugin.db.settings.first_run_setup_completed)
        assert.are.equal(false, plugin.db.settings.first_run_setup_dismissed)
    end)

    it("shows the first-run setup prompt when connection is not configured", function()
        local plugin = newPlugin({
            server_url = "",
            username = "",
            password = "",
            first_run_setup_completed = false,
            first_run_setup_dismissed = false,
        })

        local shown = plugin:maybePromptFirstRunSetup()

        assert.is_true(shown)
        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.is_true(dialog.text:find("first%-time setup wizard", 1) ~= nil)
    end)

    it("runs the first-run setup wizard and saves core settings", function()
        local plugin = newPlugin({
            server_url = "",
            username = "",
            password = "",
            first_run_setup_completed = false,
        })
        local prompts = {
            ["Local URL (home network)"] = "http://192.168.1.20:6060",
            ["KOSync username"] = "reader-one",
            ["KOSync password"] = "secret-one",
            ["Device Name"] = "Bedroom Kindle",
        }
        local tested_connection = false
        plugin.showTextInput = function(_, title, current_value, _, _, on_save)
            assert.is_not_nil(prompts[title], "unexpected prompt: " .. tostring(title))
            on_save(prompts[title])
        end
        plugin.showChoiceAction = function(_, _, ok_text, cancel_text, on_confirm, _)
            assert.are.equal("Enable", ok_text)
            assert.are.equal("Skip", cancel_text)
            on_confirm()
        end
        plugin.promptTestConnectionAfterSetup = function()
            tested_connection = true
        end

        plugin:runFirstRunSetupWizard()

        assert.are.equal("http://192.168.1.20:6060", plugin.server_url)
        assert.are.equal("reader-one", plugin.username)
        assert.are.equal("secret-one", plugin.password)
        assert.are.equal("Bedroom Kindle", plugin.device_name)
        assert.is_true(plugin.e_reader_friendly_mode)
        assert.is_true(plugin.first_run_setup_completed)
        assert.is_true(tested_connection)
    end)

    it("groups KOReader page_stat rows into historical reading sessions using the idle gap threshold", function()
        local plugin = newPlugin()

        local groups = plugin:groupHistoricalPageStats({
            { file_hash = "hash-1", title = "Book A", page = 10, start_time = 1000, duration = 120, total_pages = 100 },
            { file_hash = "hash-1", title = "Book A", page = 12, start_time = 1120, duration = 180, total_pages = 100 },
            { file_hash = "hash-1", title = "Book A", page = 20, start_time = 1800, duration = 60, total_pages = 100 },
            { file_hash = "hash-2", title = "Book B", page = 5, start_time = 2000, duration = 90, total_pages = 50 },
        }, 300)

        assert.are.equal(3, #groups)
        assert.are.equal("hash-1", groups[1].file_hash)
        assert.are.equal(10, groups[1].start_page)
        assert.are.equal(12, groups[1].end_page)
        assert.are.equal(300, groups[1].duration_seconds)
        assert.are.equal(20, groups[2].start_page)
        assert.are.equal("hash-2", groups[3].file_hash)
    end)

    it("imports historical sessions into the existing pending queue and skips duplicates on rerun", function()
        local plugin = newPlugin()
        plugin.resolveBookByHash = function(_, _, file_hash)
            if file_hash == "hash-1" then
                return { book_id = 123 }
            end
            return nil
        end
        plugin.loadHistoricalPageStatsFromPath = function()
            return {
                { file_hash = "hash-1", title = "Book A", page = 10, start_time = 1000, duration = 120, total_pages = 100 },
                { file_hash = "hash-1", title = "Book A", page = 12, start_time = 1120, duration = 180, total_pages = 100 },
                { file_hash = "hash-2", title = "Book B", page = 20, start_time = 2000, duration = 240, total_pages = 200 },
            }
        end
        local messages = {}
        plugin.showMessage = function(_, text)
            messages[#messages + 1] = text
        end

        local ok_first = plugin:importHistoricalSessionsFromPath("/tmp/statistics.sqlite3")
        local first_count = #plugin.db.pending_sessions
        local first_markers = plugin.db:getHistoricalImportCount()
        local ok_second = plugin:importHistoricalSessionsFromPath("/tmp/statistics.sqlite3")

        assert.is_true(ok_first)
        assert.is_true(ok_second)
        assert.are.equal(2, first_count)
        assert.are.equal(2, first_markers)
        assert.are.equal(2, #plugin.db.pending_sessions)
        assert.is_true(plugin.db.pending_sessions[1].bookId == 123)
        assert.is_true(plugin.db.pending_sessions[2].bookId == nil)
        assert.is_true(messages[#messages]:find("Skipped duplicates: 2", 1, true) ~= nil)
    end)

    it("keeps local URL regardless of SSID when local is configured", function()
        local plugin = newPlugin()
        plugin.server_url = "http://192.168.1.100:6060"
        plugin.remote_url = "https://example.com"

        local current_ssid = "HomeWiFi"
        NetworkMgr.getCurrentNetwork = function()
            return { ssid = current_ssid }
        end

        local first = plugin:resolveServerUrl(true)
        assert.are.equal("http://192.168.1.100:6060", first)
        assert.are.equal("local", plugin.active_url_source)
        assert.are.equal("local_first_policy", plugin.last_url_switch_reason)

        current_ssid = "CoffeeShop"
        local second = plugin:resolveServerUrl(true)
        assert.are.equal("http://192.168.1.100:6060", second)
        assert.are.equal("local", plugin.active_url_source)
        assert.are.equal("local_first_policy", plugin.last_url_switch_reason)
    end)

    it("uses remote when local recently failed", function()
        local plugin = newPlugin()
        plugin.server_url = "http://192.168.1.100:6060"
        plugin.remote_url = "https://example.com"
        plugin.local_fail_cooldown_seconds = 60

        plugin.api = {
            getLastPrimaryFailure = function()
                return {
                    url = "http://192.168.1.100:6060",
                    at = os.time(),
                    error = "timeout",
                }
            end,
        }
        NetworkMgr.getCurrentNetwork = function()
            return nil
        end

        local selected = plugin:resolveServerUrl(true)
        assert.are.equal("https://example.com", selected)
        assert.are.equal("fallback", plugin.active_url_source)
        assert.are.equal("local_recently_failed", plugin.last_url_switch_reason)
    end)

    it("sets fallback only when active source is local", function()
        local plugin = newPlugin()
        plugin.server_url = "http://192.168.1.100:6060"
        plugin.remote_url = "https://example.com"
        plugin.local_request_timeout_seconds = 2
        plugin.remote_request_timeout_seconds = 1

        NetworkMgr.getCurrentNetwork = function() return { ssid = "AnyWiFi" } end

        plugin:refreshApiClient(true)
        assert.are.equal("https://example.com", plugin.api.fallback_url)
        assert.are.equal(2, plugin.api.timeout)
        assert.are.equal(1, plugin.api.fallback_timeout)

        plugin._local_fail_cooldown_until = os.time() + 30
        plugin:refreshApiClient(true)
        assert.is_nil(plugin.api.fallback_url)
        assert.are.equal(1, plugin.api.timeout)
        assert.are.equal(1, plugin.api.fallback_timeout)
    end)

    it("rechecks local explicitly even during remote fallback cooldown", function()
        local plugin = newPlugin()
        plugin.server_url = "http://192.168.1.116:8085"
        plugin.remote_url = "http://100.71.134.66:8085"
        plugin._local_fail_cooldown_until = os.time() + 60
        plugin.api.init = function(api, server_url) api.server_url = server_url end
        plugin.api._last_primary_failure = { url = plugin.server_url, at = os.time(), error = "timeout" }

        assert.is_true(plugin:refreshApiClient(true, true))
        assert.are.equal("local", plugin.active_url_source)
        assert.are.equal(plugin.server_url, plugin.api.server_url)
        assert.are.equal(plugin.remote_url, plugin.api.fallback_url)
    end)

    it("pairs by address and PIN, restores access and never forwards the grant to an unapproved route",function()
        local plugin=newPlugin()
        plugin.api.init=function(api,url) api.server_url=url end
        plugin.api._apiPath=function(_,path) return path end
        plugin.runAdapterRequest=function(self,fn,cb) return cb(fn(self.api)) end
        plugin.api._performRequest=function(_,url,method,path,payload,headers,timeout,anonymous)
            assert.are.equal("http://192.168.1.8:8085",url)
            assert.are.equal("/device/pair",path)
            assert.are.equal("001234",payload.code)
            assert.is_true(anonymous)
            return {success=true,code=200,response={deviceToken="glr_example",deviceId="test",userId=17}}
        end
        plugin:pairReader("192.168.1.8","001 234")
        assert.is_true(plugin:isConnectionConfigured())
        assert.are.equal("",plugin.password)
        assert.are.equal("glr_example",plugin.api.session_token)
        local grant=plugin.db:getPluginSetting("reader_grant")
        local other=newPlugin({server_url=plugin.server_url,username=plugin.username,password="",reader_grant=grant,
            remote_url="http://unknown:8085"})
        other.api.init=plugin.api.init
        other:refreshApiClient(true)
        assert.are.equal("glr_example",other.api.session_token)
        assert.is_nil(other.api.fallback_url)
        other.connection_mode="remote"
        other:refreshApiClient(true)
        assert.is_nil(other.api.session_token)
        other.connection_mode="local"
        other:refreshApiClient(true)
        assert.is_nil(other.api.fallback_url)
        assert.are.equal("glr_example",other.api.session_token)
        local diagnostics=other:buildDiagnosticsSettingsSnapshot()
        assert.is_nil(diagnostics.reader_grant)
    end)

    it("does not query capabilities or Magic Shelf when checking a paired adapter",function()
        local plugin=newPlugin({password="",reader_grant={url="http://example.com",account="reader",token="glr_pin"}})
        plugin.api.init=function(api,url) api.server_url=url end
        plugin.api.getCapabilities=function() error("extra probe") end
        plugin.api.checkConnection=function(api)
            assert.are.equal("glr_pin",api.session_token)
            return true,{version="0.8.0",features={},upstream={state="offline"},uploads={pending=2}},200,
                {connection_stage="direct",request_elapsed_ms=12}
        end
        plugin.runAdapterRequest=function(self,work,cb) return cb(work(self.api)) end
        assert.is_true(plugin:testConnection(true))
        assert.are.equal("offline",plugin._direct_status.upstream.state)
        assert.are.equal(2,plugin._direct_status.uploads.pending)
    end)

    it("retries manually during cooldown and confirms identical PDF pages from the Book API",function()
        local p=newPlugin({})
        local item={bookHash="queued",fileFormat="PDF",currentPage=5,timestamp=101}
        p:queueProgressSnapshot(item,item)
        p.db.pending_progress[1].last_retry_at=os.time()
        p.refreshApiClient=function() return true end
        p.api.device_token="paired"
        local calls=0
        p.api.updateProgress=function()
            calls=calls+1
            return false,{status="conflict",conflictReason="position_changed"},200
        end
        p.api.getProgress=function()
            return true,{bookHash="queued",fileFormat="PDF",currentPage=5,source="book-api",timestamp=202}
        end
        p:syncPendingProgress(true)
        assert.are.equal(0,calls)
        assert.are.equal(1,p:syncPendingProgress(true,nil,true))
        assert.are.equal(0,p.db:getPendingProgressCount())
    end)

    it("keeps local progress and metadata without retries until delivery is confirmed",function()
        local p=newPlugin({metadata_sync_enabled=true})
        local item={bookHash="queued",fileFormat="PDF",currentPage=5,timestamp=101}
        p:queueProgressSnapshot(item,item)
        p.db.pending_metadata_items={{id=1,file_hash="queued",book_id=77,item_type="rating",dedupe_key="r",
            payload_json=json.encode({rating=3}),retry_count=0}}
        p.api.updateProgress=function() return false,{status="queued"},202 end
        p.api.submitMetadataBatch=p.api.updateProgress
        for i=1,3 do
            local done,failed=p:syncPendingProgress(true)
            assert.are.same({0,0},{done,failed})
            done,failed=p:syncPendingMetadata(true)
            assert.are.same({0,0},{done,failed})
        end
        assert.are.equal(0,p.db.pending_metadata_items[1].retry_count)
        assert.are.equal(1,p.db:getPendingProgressCount())
        p.api.updateProgress=function() return true,{},200 end
        assert.are.equal(1,p:syncPendingProgress(true))
        assert.are.equal(0,p.db:getPendingProgressCount())
    end)

    it("keeps a later page turn and its local snapshot while completing an older receipt", function()
        local p=newPlugin()
        local first={bookHash="flight",fileFormat="PDF",currentPage=12,timestamp=100}
        local later={bookHash="flight",fileFormat="PDF",currentPage=19,timestamp=101}
        p:queueProgressSnapshot(first, first)
        local last=19
        p.rememberLocalSnapshot=function(_,_,item) last=item.currentPage end
        p.api.updateProgress=function()
            p:queueProgressSnapshot(later, later)
            return true,{},200
        end
        local synced,failed=p:syncPendingProgress(true)
        assert.are.same({0,0},{synced,failed})
        assert.are.equal(19,last)
        assert.are.equal(19,json.decode(p.db.pending_progress[1].payload_json).currentPage)
        p.api.updateProgress=function() return true,{},200 end
        assert.are.equal(1,p:syncPendingProgress(true))
        assert.are.equal(0,p.db:getPendingProgressCount())
        assert.are.equal(19,last)
    end)

    it("retains paired uploads on permanent errors and retries only on manual sync", function()
        local p=newPlugin()
        p.refreshApiClient=function() return true end
        p.api.device_token="paired"
        local item={bookHash="queued",fileFormat="PDF",currentPage=5,timestamp=101}
        p:queueProgressSnapshot(item,item)
        local manual
        p.api.updateProgress=function(_,_,attempts)
            manual=attempts
            return false,"Not found",404
        end
        p:syncPendingProgress(true)
        assert.is_nil(manual)
        assert.are.equal(1,p.db:getPendingProgressCount())
        p:syncPendingProgress(true,10,true)
        assert.is_table(manual)
        assert.are.equal(1,p.db:getPendingProgressCount())
    end)

    it("manual connection test retries local and clears cooldown after success", function()
        local plugin = newPlugin({
            server_url = "http://192.168.1.116:8085",
            remote_url = "http://100.71.134.66:8085",
        })
        plugin._local_fail_cooldown_until = os.time() + 60
        plugin.api.init = function(api, server_url) api.server_url = server_url end
        plugin.api.getLastPrimaryFailure = function(api) return api._last_primary_failure end
        plugin.api._last_primary_failure = { url = plugin.server_url, at = os.time(), error = "timeout" }
        local tested = {}
        plugin.api.checkConnection = function(api)
            tested[#tested + 1] = api.server_url
            return true, {}, 200
        end
        plugin.runAdapterRequest = function(_, work, finish)
            local success, response, code, details = work(plugin.api)
            return finish(success, response, code, details)
        end
        assert.is_true(plugin:testConnection(true))
        assert.same({plugin.server_url}, tested)
        assert.are.equal(0, plugin._local_fail_cooldown_until)
        assert.is_nil(plugin.api._last_primary_failure)
        assert.is_true(plugin:refreshApiClient(true))
        assert.are.equal("local", plugin.active_url_source)
    end)

    it("allows enough time for first-use auth while testing local and remote URLs", function()
        for _, source in ipairs({ "local", "remote", "fallback" }) do
            local plugin = newPlugin()
            local received_timeout
            plugin.server_url = "http://192.168.1.100:8085"
            plugin.active_url = plugin.server_url
            plugin.active_url_source = source
            plugin.last_resolved_ssid = "HomeWiFi"
            plugin.requireReady = function() return true end
            plugin.isOnline = function() return true end
            plugin.refreshApiClient = function() return true end
            plugin.showMessage = function() end
            plugin.api = {
                setFallbackUrl = function() end,
                checkConnection = function(_, timeout)
                    received_timeout = timeout
                    return true, { accessToken = "adapter-session" }, 200
                end,
            }

            assert.is_true(plugin:testConnection(false))
            assert.are.equal(30, received_timeout)
        end
    end)

    it("tries the configured Remote URL after a Local transport failure in the same connection test", function()
        local plugin = newPlugin({
            server_url = "http://192.168.1.116:8085",
            remote_url = "http://100.64.10.20:8085",
        })
        plugin.api.init = function(api, server_url)
            if api.server_url ~= server_url then api.session_token = nil end
            api.server_url = server_url
        end
        plugin:refreshApiClient(true)
        plugin.api.session_token = "local-token"
        plugin._local_fail_cooldown_until = os.time() + 60
        local tested, reports = {}, {}
        plugin.file_logger = {
            saveConnectionReport = function(_, report) reports[#reports + 1] = report end,
        }
        plugin.api.checkConnection = function(api, _, _, skip_local_health)
            assert.is_nil(api.fallback_url)
            tested[#tested + 1] = api.server_url
            if api.server_url == plugin.server_url then
                assert.is_true(skip_local_health)
                assert.are.equal("local-token", api.session_token)
                return false, "timeout", nil, { transport_error = true }
            end
            assert.is_falsy(skip_local_health)
            assert.is_nil(api.session_token)
            api.session_token = "remote-token"
            return true, nil, 200, { connection_stage = "session_create" }
        end

        assert.is_true(plugin:testConnection(true))
        assert.same({plugin.server_url, plugin.remote_url}, tested)
        assert.are.equal("success", plugin.last_connection_test_result)
        assert.are.equal("fallback", plugin.active_url_source)
        assert.are.equal("remote-token", plugin.api.session_token)
        assert.are.equal(1, #reports)
        assert.is_truthy(reports[1]:find("Route: fallback", 1, true))
        assert.is_truthy(reports[1]:find("Local attempt: transport failure", 1, true))
        assert.is_falsy(reports[1]:find(plugin.remote_url, 1, true))
        assert.is_true(plugin:refreshApiClient())
        assert.are.equal(plugin.remote_url, plugin.api.server_url)
        assert.are.equal("remote-token", plugin.api.session_token)
    end)

    it("reports both routes once when neither Local nor Remote responds", function()
        local plugin = newPlugin({
            server_url = "http://192.168.1.116:8085",
            remote_url = "https://tailnet-router.example",
        })
        local tested, reports = {}, {}
        plugin.api.init = function(api, server_url) api.server_url = server_url end
        plugin.file_logger = {
            saveConnectionReport = function(_, report) reports[#reports + 1] = report end,
        }
        plugin.api.checkConnection = function(api, _, _, defer_diagnostics)
            tested[#tested + 1] = { api.server_url, defer_diagnostics }
            return false, "timeout", nil, { transport_error = true, connection_stage = "session_create" }
        end

        plugin:testConnection(true)
        assert.same({{plugin.server_url, true}, {plugin.remote_url, false}}, tested)
        assert.are.equal("failed", plugin.last_connection_test_result)
        assert.is_false(plugin._connection_test_running)
        assert.are.equal(1, #reports)
        assert.is_truthy(reports[1]:find("Route: fallback", 1, true))
        assert.is_truthy(reports[1]:find("Local attempt: transport failure", 1, true))
        assert.is_falsy(reports[1]:find("tailnet-router", 1, true))
    end)

    it("reports a Local HTTP rejection without trying Remote", function()
        local plugin = newPlugin({ remote_url = "http://100.64.10.20:8085" })
        plugin.api.init = function(api, server_url) api.server_url = server_url end
        local tested = {}
        plugin.api.checkConnection = function(api)
            tested[#tested + 1] = api.server_url
            return false, "Invalid username or MD5 authentication key.", 401
        end
        plugin:testConnection(true)
        assert.same({plugin.server_url}, tested)
        assert.are.equal("failed", plugin.last_connection_test_result)
        assert.are.equal("local", plugin.active_url_source)
    end)

    it("returns from Test Connection before auth and keeps the successful session", function()
        local plugin = newPlugin({ canRunAdapterTask = Grimmlink.canRunAdapterTask,
            remote_url = "https://remote.example.com" })
        local scheduled
        plugin.runAfterUiSettles = function(_, work) scheduled = work end
        local auth_runs = 0
        plugin.api.testAuth = function(client, timeout)
            assert.are.equal(30, timeout)
            assert.is_nil(client.fallback_url)
            assert.are.equal("https://remote.example.com", plugin.api.fallback_url)
            auth_runs = auth_runs + 1
            client.session_token = "adapter-token"
            client.session_expires_at = os.time() + 300
            return true, { accessToken = client.session_token }, 200
        end

        assert.is_true(plugin:testConnection(true))
        assert.are.equal(0, auth_runs)
        assert.is_true(plugin._connection_test_running)
        assert.is_false(plugin:testConnection(true))
        scheduled()
        assert.are.equal(1, auth_runs)
        assert.are.equal("adapter-token", plugin.api.session_token)
        assert.are.equal("success", plugin.last_connection_test_result)
        assert.is_false(plugin._connection_test_running)
    end)

    it("automatically saves a shareable connection log without server text", function()
        local plugin = newPlugin()
        local actual
        plugin.file_logger = {
            saveConnectionReport = function(_, report)
                actual = report
                return "/sdcard/koreader/grimmlink-connection.log"
            end,
        }
        local result = plugin:reportConnectionTest(true, "http://192.168.1.116:8085",
            "private-wifi", "local", "default_local", os.time(), false, "timeout secret-response",
            nil, {
                main_http = true,
                connection_stage = "session_check",
                handoff_trace = {"session_check / main_stock_http / 3000ms / timeout"},
            })
        assert.is_false(result)
        assert.is_string(actual)
        assert.is_truthy(actual:find("Result: failed", 1, true))
        assert.is_truthy(actual:find("main_stock_http", 1, true))
        assert.is_falsy(actual:find("secret-response", 1, true))
        assert.is_falsy(actual:find("192.168.1.116", 1, true))
        assert.is_falsy(actual:find("private-wifi", 1, true))
        assert.is_truthy(UIManager.getLastShown().title:find("grimmlink-connection.log", 1, true))
    end)

        it("saves a safe trace for a failed progress pull and keeps the on-screen result", function()
        local plugin = newPlugin()
        plugin.current_session = { file_hash = "private-book-hash", file_path = "/books/private.epub" }
        plugin.active_url_source = "local"
        local saved
        plugin.file_logger = {
            saveSyncReport = function(_, report) saved = report end,
        }
        plugin.canRunAdapterTask = function() return true end
        plugin.getSocketHandoff = function()
            return { request = function(_, _, _, _, trace)
                trace("adapter_read", "main_tcp", 20, "connected")
                trace("adapter_read", "worker_http_inherited", 15000, "timeout")
                trace("adapter_read", "worker_http_inherited", 1, "private response")
                return nil, "timeout private-response https://private.example"
            end }
        end
        plugin.api.getProgress = function(api)
            local _, message = api.request_transport({method = "GET"}, 15)
            return false, message
        end
        plugin:manualPullProgress()
        assert.is_string(saved)
        assert.is_truthy(saved:find("Operation: progress_pull", 1, true))
        assert.is_truthy(saved:find("Result: failed", 1, true))
        assert.is_truthy(saved:find("adapter_read / main_tcp / 20ms / connected", 1, true))
        assert.is_truthy(saved:find("adapter_read / worker_http_inherited / 15000ms / timeout", 1, true))
        assert.is_falsy(saved:find("private", 1, true))
        assert.is_truthy(table.concat(UIManager.getShownTexts(), " "):find("Try again", 1, true))
    end)

    it("masks credentials and reader proof in logs and diagnostics", function()
        local logger = dofile("grimmlink_file_logger.lua")
        for _, line in ipairs({
            "Authorization: Bearer private1",
            "authorization: Basic private2",
            "X-Reader-Proof: private3",
            "X-Reader-Nonce=private4",
            '{"deviceToken": "private5", "password": "test private6"}',
            "pairingCode=private7",
            "https://private8:secret@host/device/route/private9?token=private10",
            "glr_private11" .. string.rep("X", 35),
        }) do
            assert.is_nil(logger:_sanitizeMessage(line):find("private", 1, true))
        end
        assert.are.equal("progress HTTP 202", logger:_sanitizeMessage("progress HTTP 202"))
        assert.is_nil(logger:_sanitizeMessage('{"code":"123456"}'):find("123456", 1, true))
    end)

    it("saves sync reports in their own bounded file", function()
        local lfs = require("lfs")
        local logger = dofile("grimmlink_file_logger.lua")
        local dir = "sync-log-test-" .. tostring(os.time())
        assert(lfs.mkdir(dir))
        local sync_path = dir .. "/grimmlink-sync.log"
        local connection_path = dir .. "/grimmlink-connection.log"
        local ok, err = pcall(function()
            local log = logger:new({log_dir = dir, max_sync_bytes = 128})
            assert.are.equal(connection_path, log:saveConnectionReport("test connection\nX-Reader-Proof: private1"))
            assert.are.equal(sync_path, log:saveSyncReport("first sync\nBearer private2"))
            assert.are.equal(sync_path, log:saveSyncReport("second sync"))
            local file = assert(io.open(sync_path, "rb"))
            local reports = file:read("*a")
            file:close()
            assert.is_truthy(reports:find("first sync", 1, true))
            assert.is_truthy(reports:find("second sync", 1, true))
            assert.is_nil(reports:find("private", 1, true))
            assert.are.equal(sync_path, log:saveSyncReport(string.rep("x", 80)))
            assert.is_true(lfs.attributes(sync_path, "size") <= 128)
            file = assert(io.open(connection_path, "rb"))
            local connection = file:read("*a")
            file:close()
            assert.is_truthy(connection:find("test connection", 1, true))
            assert.is_nil(connection:find("private", 1, true))
        end)
        os.remove(sync_path)
        os.remove(connection_path)
        lfs.rmdir(dir)
        assert.is_true(ok, err)
    end)

it("writes the latest connection report to its own .log file", function()
        local lfs = require("lfs")
        local logger = dofile("grimmlink_file_logger.lua")
        local dir = "connection-log-test-" .. tostring(os.time())
        assert(lfs.mkdir(dir))
        local path = dir .. "/grimmlink-connection.log"
        local ok, err = pcall(function()
            local file_logger = logger:new({log_dir = dir})
            assert.are.equal(path, file_logger:saveConnectionReport("old report"))
            assert.are.equal(path, file_logger:saveConnectionReport("latest report"))
            local file = assert(io.open(path, "r"))
            local content = file:read("*a")
            file:close()
            assert.is_truthy(content:find("latest report", 1, true))
            assert.is_falsy(content:find("old report", 1, true))
        end)
        os.remove(path)
        lfs.rmdir(dir)
        assert.is_true(ok, err)
    end)

        it("waits for Android Local Test Connection HTTP in a worker", function()
        local plugin = newPlugin()
        local pending, worker
        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, work) pending[#pending + 1] = work end
        pending = {}
        plugin.getSocketHandoff = function()
            return {
                supports = function() return true end,
                request = function(_, timeout, run_worker, _, trace, interactive)
                    assert.is_true(interactive)
                    assert.are.equal(15, timeout)
                    local completed, code = run_worker(function() return 200 end)
                    assert.is_true(completed)
                    trace("session_create", "worker_http_inherited", 10, code)
                    return 1, code
                end,
                requestInMain = function() error("HTTP response waited for on UI") end,
            }
        end
        plugin.canRunAdapterTask = function() return true end
        plugin.runAdapterTask = function(_, work, finish)
            worker = function() finish(true, work()) end
        end
        plugin.api.checkConnection = function(api)
            local ok, code = api.request_transport({url = api.server_url, method = "POST"}, 30)
            return ok ~= nil, {}, code, { connection_stage = "session_create" }
        end
        local ok, err = pcall(function()
            assert.is_true(plugin:testConnection(true))
            while #pending > 0 do table.remove(pending, 1)() end
            assert.is_function(worker)
            assert.is_true(plugin._connection_test_running)
            worker()
            while #pending > 0 do table.remove(pending, 1)() end
            assert.are.equal("success", plugin.last_connection_test_result)
            assert.is_truthy(UIManager.getLastShown().title:find("Transport: Socket handoff", 1, true))
        end)
        UIManager.scheduleIn = original_schedule
        assert.is_true(ok, err)
    end)

        it("uses stock LuaSocket only when the worker request could not be sent", function()
        for _, safe_to_retry in ipairs({true, false}) do
            local plugin = newPlugin()
            local main_calls, worker_calls = 0, 0
            plugin.canRunAdapterTask = function() return true end
            plugin.getSocketHandoff = function()
                return {
                    request = function()
                        worker_calls = worker_calls + 1
                        return nil, "timeout", nil, safe_to_retry
                    end,
                    requestInMain = function()
                        main_calls = main_calls + 1
                        return 1, 200
                    end,
                }
            end
            local function auth(client)
                local ok, code = client.request_transport({method = "POST"}, 15)
                return ok == 1, nil, code
            end
            local function finish(success, _, code, details)
                assert.are.equal(safe_to_retry, success)
                assert.are.equal(safe_to_retry and 200 or "timeout", code)
                assert.are.equal(safe_to_retry, details.main_http)
            end
            assert.is_true(plugin:runAdapterRequest(auth, finish, nil, true, true))
            assert.are.equal(1, worker_calls)
            assert.are.equal(safe_to_retry and 1 or 0, main_calls)
        end
    end)

    it("retains auth from the standard worker when the following request fails", function()
        local plugin = newPlugin()
        plugin.getSocketHandoff = function() return nil end
        plugin.api.testAuth = function(api)
            api.session_token = "worker-session"
            api.session_expires_at = os.time() + 180
            return true, {}, 200
        end
        plugin:runAdapterRequest(function(api)
            assert.is_true(api:testAuth())
            return false, "timeout"
        end, function(success, message)
            assert.is_false(success)
            assert.are.equal("timeout", message)
            assert.are.equal("worker-session", plugin.api.session_token)
        end)
    end)

it("keeps a new session as soon as auth succeeds even if the following request times out", function()
        local plugin = newPlugin()
        local api = plugin.api
        local auth_runs, reads = 0, 0
        plugin.getSocketHandoff = function()
            return { request = function(_, _, run_worker)
                local completed, result = run_worker(function() return 200 end)
                assert.is_true(completed)
                return 1, result
            end }
        end
        plugin.runAdapterTask = function(_, work, finish) finish(true, work()) end
        api.testAuth = function(client)
            auth_runs = auth_runs + 1
            client.session_token = "fresh-session"
            client.session_expires_at = os.time() + 180
            return true, {}, 200
        end
        local results = {}
        local function pull(client)
            if not client.session_token then assert.is_true(client:testAuth()) end
            assert.are.equal("fresh-session", api.session_token)
            reads = reads + 1
            if reads == 1 then return false, "timeout" end
            return true, {}, 200
        end
        for _ = 1, 2 do
            plugin:runAdapterRequest(pull, function(success) results[#results + 1] = success end)
        end
        assert.same({false, true}, results)
        assert.are.equal(1, auth_runs)
    end)

    it("reuses a failed auth attempt for work that was already queued", function()
        local plugin = newPlugin()
        local pending, results, auth_runs = {}, {}, 0
        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, work) pending[#pending + 1] = work end
        plugin.getSocketHandoff = function() return {} end
        plugin.api.testAuth = function()
            auth_runs = auth_runs + 1
            return false, "timeout"
        end
        local function pull(client) return client:testAuth() end
        local function finish(success, response)
            assert.is_false(success)
            results[#results + 1] = response
        end
        local ok, err = pcall(function()
            plugin:runAdapterRequest(pull, finish)
            plugin:runAdapterRequest(pull, finish)
            while #pending > 0 do table.remove(pending, 1)() end
            assert.same({"timeout", "timeout"}, results)
            assert.are.equal(1, auth_runs)
            plugin:runAdapterRequest(pull, finish)
            while #pending > 0 do table.remove(pending, 1)() end
            assert.are.equal(2, auth_runs)
        end)
        UIManager.scheduleIn = original_schedule
        assert.is_true(ok, err)
    end)

    it("uses the asynchronous HTTP policy for both automatic and manual pulls", function()
        for _, manual in ipairs({false, true}) do
            local plugin = newPlugin()
            local session = { file_hash = "hash-main", file_path = "/books/demo.epub" }
            plugin.current_session = session
            local calls = 0
            plugin.runAdapterRequest = function(_, _, finish, _, _, interactive)
                calls = calls + 1
                assert.is_true(interactive)
                finish(nil)
            end
            if manual then
                plugin:manualPullProgress()
            else
                assert.is_true(plugin:maybePullRemoteProgress(session.file_hash, session.file_path))
            end
            assert.are.equal(1, calls)
            assert.is_nil(session.progress_pull)
        end
    end)

it("runs a socket worker through the scheduler and reuses a queued session", function()
        local plugin = newPlugin()
        local pending, callbacks, tokens = {}, {}, {}
        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, work) pending[#pending + 1] = work end
        plugin.getSocketHandoff = function()
            return { request = function(_, _, run_worker, cancelled, trace)
                assert.is_false(cancelled())
                trace("session_check", "main_tcp", 8, "connected")
                local completed, status = run_worker(function() return 200 end)
                assert.is_true(completed)
                return 1, status
            end }
        end
        plugin.runAdapterTask = function(_, work, finish)
            pending[#pending + 1] = function() finish(true, work()) end
        end
        local ok, err = pcall(function()
            for i = 1, 2 do
                assert.is_true(plugin:runAdapterRequest(function(api)
                    tokens[i] = api.session_token
                    local _, status = api.request_transport({}, 4)
                    api.session_token = "shared-token"
                    return true, {}, status
                end, function(success, _, status, details)
                    assert.is_true(success)
                    assert.are.equal(200, status)
                    assert.are.equal(1, #details.handoff_trace)
                    callbacks[#callbacks + 1] = i
                end))
            end
            assert.same({}, callbacks)
            while #pending > 0 do table.remove(pending, 1)() end
            assert.same({1, 2}, callbacks)
            assert.are.equal("shared-token", tokens[2])
        end)
        UIManager.scheduleIn = original_schedule
        assert.is_true(ok, err)
    end)

    it("releases the handoff queue when launching the worker raises an error", function()
        local plugin = newPlugin()
        local pending, results = {}, {}
        local launches = 0
        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, work) pending[#pending + 1] = work end
        plugin.runAdapterTask = function(_, work, complete)
            launches = launches + 1
            if launches == 1 then error("private launch detail") end
            pending[#pending + 1] = function() complete(true, work()) end
        end
        local ok, err = pcall(function()
            for _ = 1, 2 do
                plugin:runSocketHandoffJob(function(run_worker)
                    local completed, result = run_worker(function() return "second request complete" end)
                    return completed and result or result.error
                end, function(completed, result)
                    assert.is_true(completed)
                    results[#results + 1] = result
                end)
            end
            while #pending > 0 do table.remove(pending, 1)() end
            assert.same({"HTTP worker launch failed", "second request complete"}, results)
            assert.are.equal(0, #plugin._handoff_queue)
        end)
        UIManager.scheduleIn = original_schedule
        assert.is_true(ok, err)
    end)

    it("shows the Adapter's auth error after a background connection test", function()
        local plugin = newPlugin({ canRunAdapterTask = Grimmlink.canRunAdapterTask })
        plugin.api.testAuth = function() return false, "Link this Grimmory account", 501 end
        assert.is_true(plugin:testConnection(false))
        assert.are.equal("account_link_required", plugin.last_connection_error_category)
        assert.is_truthy(UIManager:getLastShown().text:find("Link this Grimmory account", 1, true))
        assert.is_false(plugin._connection_test_running)
    end)

    it("leaves the optional remote URL empty when the setup field contains only a scheme", function()
        local plugin = newPlugin()
        plugin.markFirstRunSetupCompleted = function() end
        plugin:saveConnectionSettings(" http://example.com:8085/ ", "reader", "password", "http://", { prompt_test = false })
        assert.are.equal("http://example.com:8085", plugin.server_url)
        assert.are.equal("", plugin.remote_url)
    end)

    it("uses URL nickname for target display when configured", function()
        local plugin = newPlugin()
        plugin.local_url_nickname = "My Home API"
        plugin.remote_url_nickname = "My Remote API"

        local local_target = plugin:getTargetDisplayLabel("local")
        assert.are.equal("My Home API", local_target)

        local remote_target = plugin:getTargetDisplayLabel("remote")
        assert.are.equal("My Remote API", remote_target)
    end)

    it("allows setup flow to skip immediate test prompt via saveConnectionSettings options", function()
        local plugin = newPlugin()
        local prompted = false
        local saved_callback = false
        plugin.promptTestConnectionAfterSetup = function()
            prompted = true
        end

        plugin:saveConnectionSettings("http://192.168.1.10:6060", "reader", "secret", "https://grimmory.example.com", {
            prompt_test = false,
            on_saved = function()
                saved_callback = true
            end,
        })

        assert.are.equal("http://192.168.1.10:6060", plugin.server_url)
        assert.are.equal("https://grimmory.example.com", plugin.remote_url)
        assert.are.equal("reader", plugin.username)
        assert.are.equal("secret", plugin.password)
        assert.is_true(saved_callback)
        assert.is_false(prompted)
    end)

    it("does not restore an old LAN route from work completed after a network change", function()
        local plugin = newPlugin()
        plugin.api.reader_route={id="paired"}
        plugin.getSocketHandoff=function() return nil end
        plugin.refreshApiClient=function() return true end
        plugin.sync_on_network_connected=false
        local deliver
        plugin.runAdapterTask=function(_,work,finish)
            local result=work()
            deliver=function() finish(true,result) end
        end
        local accepted
        plugin:runAdapterRequest(function(api)
            api.route_result={source="local",url="http://lan"}
            return true,{},200
        end,function(ok) accepted=ok end)
        plugin:onNetworkConnected()
        plugin.api.route_result={source="remote",url="http://tail"}
        deliver()
        assert.is_true(accepted)
        assert.are.equal("remote",plugin.api.route_result.source)
    end)

    it("skips immediate onNetworkConnected sync during resume grace window", function()
        local plugin = newPlugin()
        plugin.startSession = function() end
        local refresh_calls = 0
        local scheduled_calls = 0
        plugin.ensureMainMenuRegistered = function() end
        plugin.refreshApiClient = function()
            refresh_calls = refresh_calls + 1
            return true
        end
        plugin.schedulePendingSync = function()
            scheduled_calls = scheduled_calls + 1
        end
        plugin.sync_on_network_connected = true
        plugin.resume_network_grace_seconds = 8
        plugin.isOnline = function() return true end

        plugin:onResume()
        assert.is_true(refresh_calls >= 1)
        assert.are.equal(1, scheduled_calls)

        plugin:onNetworkConnected()
        assert.are.equal(1, scheduled_calls)

        plugin._last_resume_at = os.time() - 20
        plugin:onNetworkConnected()
        assert.are.equal(2, scheduled_calls)
    end)

    it("routes dispatcher action callbacks to pending sync, connection test, and shelf sync", function()
        local plugin = newPlugin()
        local pending_silent = nil
        local test_connection_calls = 0
        local shelf_silent = nil
        local settled_calls = 0

        plugin.syncPendingNow = function(_, silent)
            pending_silent = silent
        end
        plugin.testConnection = function()
            test_connection_calls = test_connection_calls + 1
        end
        plugin.syncShelfNow = function(_, silent)
            shelf_silent = silent
        end
        plugin.runAfterUiSettles = function(_, callback)
            settled_calls = settled_calls + 1
            callback()
        end

        plugin:onGrimmLinkSyncPending()
        plugin:onGrimmLinkTestConnection()
        plugin:onGrimmLinkSyncShelf()

        assert.is_false(pending_silent)
        assert.are.equal(1, test_connection_calls)
        assert.are.equal(1, settled_calls)
        assert.is_false(shelf_silent)
    end)

    local function readingPlugin()
        local plugin = newPlugin({refreshApiClient=function() return true end, shelf_sync_enabled=true,
            sync_regular_shelf_enabled=true, selected_regular_shelf_id=3, selected_regular_shelf_name="Books"})
        plugin.runAdapterRequest=function(self,work,cb) return cb(work(self.api)) end
        plugin.api.getContinueReading=function()
            return true,{items={{bookId=1,bookFileId=4,fileFormat="EPUB",title="Novel",percentage=0,lastRead=100}}}
        end
        plugin.api.resolveDownloadHash=function() return "digest" end
        plugin.api.getCapabilities=function() return {regularShelfMembershipWrite=true} end
        plugin.api.downloadBookToFile=function() error("unexpected download") end
        return plugin
    end

    it("opens a verified local copy from Continue Reading, including offline after restart", function()
        local plugin = readingPlugin()
        local path = "test/main_helpers_spec.lua"
        plugin.db.getShelfMappingsForBook=function() return {{local_path=path}} end
        plugin.calculateBookHash=function() return "digest" end
        local menu = {}
        plugin:addToMainMenu(menu)
        findMenuItem(menu.grimmlink.sub_item_table,"Continue Reading").callback()
        local list = UIManager:getLastShown()
        assert.matches("0%% · Novel",list.buttons[1][1].text)
        list.buttons[1][1].callback()
        local opened
        plugin.ui.switchDocument=function(_,name) opened=name end
        UIManager:getLastShown().buttons[1][1].callback()
        assert.are.equal(path,opened)
        assert.are.equal("digest",plugin.db:getBookByFilePath(path).file_hash)
        local second = newPlugin({db=plugin.db,isOnline=function() return false end})
        second.runAdapterRequest=function() error("unexpected network") end
        second.calculateBookHash=plugin.calculateBookHash
        second.ui.switchDocument=plugin.ui.switchDocument
        opened=nil
        second:showContinueReading()
        assert.matches("Offline",UIManager:getLastShown().title)
        UIManager:getLastShown().buttons[1][1].callback()
        UIManager:getLastShown().buttons[1][1].callback()
        assert.are.equal(path,opened)
        second.username="other"
        second:showContinueReading()
        assert.matches("No saved list",UIManager:getLastShown().title)
    end)

    it("never opens a replaced file or applies a delayed list across accounts", function()
        local plugin = readingPlugin()
        plugin.db.getLatestBookPathByBookId=function() return "test/main_helpers_spec.lua" end
        plugin.calculateBookHash=function() return "digest" end
        plugin.openReadingFile=function() error("wrong copy") end
        plugin:showContinueReading()
        UIManager:getLastShown().buttons[1][1].callback()
        plugin.calculateBookHash=function() return "replacement" end
        UIManager:getLastShown().buttons[1][1].callback()
        local message = UIManager:getLastShown()
        assert.matches("file changed",message.text)
        local callback
        plugin.runAdapterRequest=function(_,work,cb) callback=cb end
        plugin:showContinueReading()
        plugin.username="other"
        callback(true,{items={}})
        assert.are.equal(message,UIManager:getLastShown())
    end)

    it("uses the selected shelf with separate consent for membership and download", function()
        local plugin = readingPlugin()
        local reads, writes, syncs = 0, 0, 0
        plugin.api.getShelfBooks=function(_,id,kind)
            assert.are.equal(3,id)
            assert.are.equal("regular",kind)
            reads=reads+1
            return true,writes==0 and {} or {{bookId=1,bookFileId=4,title="Novel"}}
        end
        plugin.api.addReadingBookToShelf=function(_,sid,bid)
            assert.are.equal(3,sid)
            assert.are.equal(1,bid)
            writes=writes+1
            return true,nil,200
        end
        plugin.shelf_sync={
            prepareSyncPlan=function(_,opts)
                assert.is_true(opts.preview)
                return {cleanup={download_dir="/books"},result={errors={}}}
            end,
            describePreview=function()
                return {downloads={{book_id=1,title="Novel"}},updates={},removals={},pending={},kb=1,unknown=0}
            end,
        }
        plugin.syncShelfNow=function(_,silent,opts)
            assert.is_true(opts.reviewed)
            syncs=syncs+1
        end
        local function check()
            plugin:showContinueReading()
            UIManager:getLastShown().buttons[1][1].callback()
            local detail=UIManager:getLastShown()
            assert.are.equal("Check Shelf Sync",detail.buttons[1][1].text)
            detail.buttons[1][1].callback()
        end
        check()
        assert.are.equal(0,writes)
        UIManager:getLastShown().buttons[1][2].callback()
        assert.are.equal(0,writes)
        check()
        local offer=UIManager:getLastShown()
        assert.are.equal("Add to Shelf",offer.buttons[1][1].text)
        offer.buttons[1][1].callback()
        assert.are.equal(1,writes)
        assert.are.equal(0,syncs)
        assert.matches("Preview",UIManager:getLastShown().title)
        UIManager:getLastShown().buttons[2][2].callback()
        check()
        assert.are.equal(1,writes)
        assert.are.equal(0,syncs)
        UIManager:getLastShown().buttons[2][1].callback()
        assert.are.equal(1,syncs)
        assert.are.equal(5,reads)
    end)

    it("does not add a pending removal or follow a changed shelf selection", function()
        local plugin=readingPlugin()
        plugin.api.getShelfBooks=function() return true,{} end
        plugin.api.addReadingBookToShelf=function() error("unexpected write") end
        local function check()
            plugin:showContinueReading()
            UIManager:getLastShown().buttons[1][1].callback()
            UIManager:getLastShown().buttons[1][1].callback()
        end
        check()
        plugin.selected_regular_shelf_id=4
        UIManager:getLastShown().buttons[1][1].callback()
        plugin.db.getPendingShelfRemovals=function() return {{book_id=1}} end
        check()
        assert.matches("pending removal",UIManager:getLastShown().text)
    end)

    it("retains a saved list on temporary failure but clears it on access denial", function()
        local plugin=readingPlugin()
        plugin:showContinueReading()
        plugin.api.getContinueReading=function() return false,nil,502 end
        plugin:showContinueReading()
        assert.matches("Saved list",UIManager:getLastShown().title)
        plugin.api.getContinueReading=function() return false,nil,403 end
        plugin:showContinueReading()
        assert.matches("access denied",UIManager:getLastShown().text)
        plugin.isOnline=function() return false end
        plugin:showContinueReading()
        assert.matches("No saved list",UIManager:getLastShown().title)
    end)

    it("opens Sync Center locally and runs pending work before shelf sync", function()
        local calls = {}
        local plugin = newPlugin({
            shelf_sync_enabled=true, requireReady=function() return true end,
            syncPendingNow=function() calls[#calls+1]="queue" return {progress_paused=1} end,
            syncShelfNow=function() calls[#calls+1]="shelf" end,
        })
        plugin:rememberQueueResult({progress_synced=2})
        plugin:rememberShelfResult({synced=3, errors={"issue"}})
        local menu = {}
        plugin:addToMainMenu(menu)
        findMenuItem(menu.grimmlink.sub_item_table, "Sync Center").callback()
        local center = UIManager:getLastShown()
        assert.matches("2 synced", center.title)
        assert.matches("3 downloaded", center.title)
        assert.same({}, calls)
        center.buttons[1][1].callback()
        assert.same({"queue", "shelf"}, calls)
    end)

    it("shows a busy dialog before dispatch, ignores a second tap and waits for receipts before shelves", function()
        local pending, requests, shelves = {}, {}, 0
        local plugin = newPlugin({
            shelf_sync_enabled=true, pending_sync=require("grimmlink_pending_sync").new(),
            canRunAdapterTask=function() return true end,
            refreshApiClient=function() return true end,
            runAfterUiSettles=function(_, work) pending[#pending+1]=work end,
            runAdapterRequest=function(_, work, cb) requests[#requests+1]={work=work,cb=cb} end,
            syncShelfNow=function() shelves=shelves+1 end,
        })
        plugin.api.updateProgress=function(api)
            local ok,code,result=api:request("GET","/receipt")
            return ok,result,code
        end
        local item={bookHash="queued",fileFormat="PDF",currentPage=5,timestamp=101}
        plugin:queueProgressSnapshot(item,item)
        local press=plugin:showSyncCenter().buttons[1][1].callback
        press()
        press()
        assert.matches("Checking pending",UIManager:getLastShown().title)
        assert.are.equal(1,#pending)
        table.remove(pending,1)()
        assert.matches("Reading positions",UIManager:getLastShown().title)
        table.remove(pending,1)()
        assert.are.equal(1,#requests)
        assert.are.equal(0,shelves)
        local req=requests[1]
        req.cb(req.work({request=function(_,method,path)
            assert.are.equal("GET",method)
            assert.are.equal("/receipt",path)
            return true,202,{status="queued"}
        end}))
        assert.are.equal(1,plugin.db:getPendingProgressCount())
        assert.are.equal(1,shelves)
        assert.is_nil(plugin._pending_job)
    end)

    it("stops Sync All after an in-flight request and does not launch the next request or shelf",function()
        local respond, sent, shelves=nil,0,0
        local plugin=newPlugin({
            canRunAdapterTask=function() return true end,
            runAdapterRequest=function(_,_,cb) sent=sent+1; respond=cb end,
            syncPendingNow=function(_,_,opts)
                opts.job.api:request("GET","/first")
                opts.job.api:request("GET","/second")
                return {}
            end,
            syncShelfNow=function() shelves=shelves+1 end,
        })
        plugin:startPendingSync({include_shelves=true})
        UIManager:getLastShown().buttons[1][1].callback()
        respond(true,{},200)
        assert.are.equal(1,sent)
        assert.are.equal(0,shelves)
        assert.is_nil(plugin._pending_job)
    end)

    it("keeps the last 25 distinct consecutive positions and saves the current point before restoring", function()
        local plugin = newPlugin({isOnline=function() return false end})
        plugin.current_session = {file_hash="novel", file_path="/books/demo.epub"}
        for i=1,26 do
            plugin:saveReadingPoint("novel",{location="/body/"..i,currentPage=i,fileFormat="EPUB",timestamp=100+i})
        end
        plugin:saveReadingPoint("novel",{location="/body/26",currentPage=26,fileFormat="EPUB"})
        assert.is_false(plugin:saveReadingPoint("novel",{currentPage=27,fileFormat="EPUB"}))
        local history = plugin:showProgressHistory()
        assert.matches("1/7",history.title)
        assert.matches("Page 26",history.buttons[1][1].text)
        local applied
        plugin.applyRemoteProgress=function(_,point)
            applied=point
            assert.matches("Page 4",plugin:showProgressHistory().buttons[1][1].text)
            return true
        end
        history.buttons[1][1].callback()
        assert.is_nil(applied)
        UIManager:getLastShown().buttons[1][1].callback()
        assert.are.equal("/body/26",applied.location)
        assert.matches("Page 26",plugin:showProgressHistory().buttons[1][1].text)
        plugin.username="another"
        assert.matches("No saved positions",plugin:showProgressHistory().title)
    end)

    it("ignores delayed history responses and restores after changing the document", function()
        local plugin = newPlugin({refreshApiClient=function() return true end})
        plugin.current_session = {file_hash="novel",file_path="/books/demo.epub"}
        local cb
        plugin.runAdapterRequest=function(_,work,callback) cb=callback end
        plugin.applyRemoteProgress=function() error("unexpected restore") end
        plugin:showProgressHistory().buttons[1][1].callback()
        local session = plugin.current_session
        plugin.current_session = nil
        local last = UIManager:getLastShown()
        cb(true,{{location="/a",fileFormat="EPUB"}})
        assert.are.equal(last,UIManager:getLastShown())
        plugin.current_session = session
        plugin:showProgressHistory().buttons[1][1].callback()
        cb(true,{{location="/a",fileFormat="EPUB"}})
        local remote = UIManager:getLastShown()
        assert.matches("Adapter history",remote.title)
        remote.buttons[1][1].callback()
        plugin.ui.document.file = "/books/next.epub"
        UIManager:getLastShown().buttons[1][1].callback()
    end)

    local function collectionPlugin()
        local p=newPlugin({shelf_sync_enabled=true,requireReady=function() return true end,
            refreshApiClient=function() return true end,runAdapterRequest=function(self,work,cb) cb(work(self.api)) end})
        p.api.getCapabilities=function() return {shelfDeltaV1=true,magicShelfSync=true,regularShelfMembershipWrite=true} end
        p.api.getShelves=function(_,kind) return true,{{type=kind,id=9,name=kind}} end
        p.api.getShelfChanges=function(_,id,kind,base)
            if kind=="magic" and p.pause then return false,"Gone",404 end
            p.lastBase=base
            local books=p.empty and {} or {{bookId=1,bookFileId=10,title="One"}}
            return true,{total=#books,books=books,revision=p.empty and "new" or "old"}
        end
        p.db.getAllShelfSyncEntries=function() return p.tracked or {} end
        p.db.getPendingShelfRemovals=function() return {} end
        p.db.removeShelfMappingOnly=function() p.unlinked=true end
        p.shelf_sync={
            prepareSyncPlan=function(_,opts)
                p.planned=opts
                return {cleanup={download_dir="/books"},result={errors={},failed=0},download_queue={}}
            end,
            describePreview=function() return {downloads={},updates={},kb=0,unknown=0} end,
            deleteLocalBook=function() p.deleted=true return true end,
            resolveDownloadDir=function() return "/books" end,
        }
        p._showSyncCompletionSummary=function(_,result) p.result=result end
        p._broadcastSyncResult=function() end
        return p
    end

    it("saves multiple shelf types without starting a download, and isolates selections by account",function()
        local p=collectionPlugin()
        p:showMyShelves()
        UIManager:getLastShown().buttons[2][1].callback()
        UIManager:getLastShown().buttons[3][3].callback()
        assert.matches("1 unique books",UIManager:getLastShown().title)
        assert.are.equal(1,#p:getShelfSelections())
        UIManager:getLastShown().buttons[3][2].callback()
        assert.are.equal(2,#p:getShelfSelections())
        assert.is_nil(p.planned)
        assert.is_true(p:getSelectedShelfIdsByType().magic["9"])
        p.username="other"
        assert.are.equal(0,#p:getShelfSelections())
        p.username="reader"
        p:saveShelves({})
        assert.is_nil(p:getActiveShelfSelection())
    end)

    it("runs one plan, commits revisions only on success and allows a forced full read",function()
        local p=collectionPlugin()
        p:saveShelves({{id=9,type="regular"},{id=9,type="magic"}})
        p:syncShelfNow(false)
        assert.are.equal(1,#p.planned.preloaded_remote_books)
        assert.are.equal(2,#p.planned.collection.memberships["1"])
        assert.is_false(p.planned.remote_delete_sync)
        assert.are.equal(1,p.result.duplicates)
        p:syncShelfNow(false)
        assert.are.equal("old",p.lastBase.revision)
        p:syncShelfNow(false,{force_full=true})
        assert.is_nil(p.lastBase)
    end)

    it("checks the compact paired index before scanning mappings and bypasses it on demand",function()
        local p=collectionPlugin()
        p.two_way_shelf_delete_sync=false
        p.api.reader_route={id="reader"}
        p:saveShelves({{id=9,type="regular"},{id=9,type="magic"}})
        p:syncShelfNow(false)
        local n=0
        p.api._apiPath=function(_,path) return path end
        p.api.request=function(_,method,path,rows)
            n=n+1
            assert.are.equal("/device/inventory",path)
            assert.are.equal("old",rows[1].revision)
            assert.are.equal("magic",rows[2].kind)
            return true,200,{unchanged=n==1,cachedAt=100}
        end
        local result
        p.planned=nil
        p:syncShelfNow(false,{on_complete=function(r) result=r end})
        assert.is_nil(p.planned)
        assert.is_true(result.snapshot_unchanged)
        assert.are.equal(1,n)
        p:syncShelfNow(false)
        assert.is_table(p.planned)
        p:syncShelfNow(false,{force_full=true})
        assert.are.equal(2,n)
        assert.is_nil(p.lastBase)
    end)

    it("defers changed editions for review on silent sync",function()
        local p=collectionPlugin()
        p.two_way_shelf_delete_sync=false
        p.api.reader_route={id="reader"}
        p:saveShelves({{id=9,type="regular"}})
        p:syncShelfNow(false)
        p.tracked={{book_id=1,shelf_type="regular",shelf_id=9,local_path="/one.epub",downloaded_by_grimmlink=1}}
        p.planned=nil
        p.api.getShelfChanges=function()
            return true,{total=1,books={{bookId=1,bookFileId=12,title="One"}},revision="updated"}
        end
        p:syncShelfNow(true,{force_full=true})
        assert.is_nil(p.planned)
        assert.is_nil(p.deleted)
        assert.are.equal("old",p.db:getPluginSetting(p:shelfRoot().."regular/9").revision)
    end)

    it("keeps the old revision when a later download fails or is cancelled",function()
        local p=collectionPlugin()
        p:syncShelfNow(false)
        p.empty=true
        local original=p.shelf_sync.prepareSyncPlan
        p.shelf_sync.prepareSyncPlan=function(_,opts)
            return {cleanup={download_dir="/books"},result={errors={"HTTP 502"},failed=1}}
        end
        p:syncShelfNow(false)
        assert.are.equal("old",p.lastBase.revision)
        p.shelf_sync.prepareSyncPlan=function()
            return {cleanup={},result={cancelled=true,errors={}}}
        end
        p:syncShelfNow(false)
        assert.are.equal("old",p.lastBase.revision)
        p.shelf_sync.prepareSyncPlan=original
        p:syncShelfNow(false)
        assert.are.equal("old",p.lastBase.revision)
    end)

    it("unlinks a removed regular membership without deleting a Magic Shelf copy",function()
        local p=collectionPlugin()
        p:saveShelves({{id=9,type="regular"},{id=9,type="magic"}})
        p:syncShelfNow(false)
        p.tracked={{book_id=1,shelf_type="regular",shelf_id=9,local_path="/one.epub",downloaded_by_grimmlink=1}}
        p.shelf_sync.managedFileStamp=function() return "one" end
        p.db:savePluginSetting(p.planned.collection.stamp_prefix.."1",{stamp="one",file=10})
        p.two_way_shelf_delete_sync=true
        local read=p.api.getShelfChanges
        p.api.getShelfChanges=function(api,id,kind,base)
            p.empty=kind=="regular"
            return read(api,id,kind,base)
        end
        p:syncShelfNow(false)
        assert.is_true(p.unlinked)
        assert.is_nil(p.deleted)
        assert.are.equal("magic",p.planned.collection.memberships["1"][1].type)
    end)

    it("keeps a shared copy and freezes cleanup when a Magic Shelf is paused",function()
        local p=collectionPlugin()
        p:saveShelves({{id=9,type="regular"},{id=9,type="magic"}})
        p.tracked={{book_id=2,shelf_type="regular",shelf_id=9,local_path="/shared.epub",downloaded_by_grimmlink=1}}
        p.pause=true
        p:syncShelfNow(false)
        assert.is_nil(p.unlinked)
        assert.is_nil(p.deleted)
        assert.matches("Paused",p.result.errors[1])
        p.pause=false
        p:syncShelfNow(false)
        assert.is_true(p.unlinked)
        assert.is_nil(p.deleted)
    end)

    it("keeps a replaced file, and only deletes an unchanged managed file after review",function()
        local p=collectionPlugin()
        p:syncShelfNow(false)
        p.tracked={{book_id=1,shelf_type="regular",shelf_id=9,local_path="/one.epub",downloaded_by_grimmlink=1}}
        p.shelf_sync.managedFileStamp=function() return "one" end
        local k=p.planned.collection.stamp_prefix.."1"
        p.db:savePluginSetting(k,{stamp="old",file=10})
        p.empty=true
        p.two_way_shelf_delete_sync=true
        p:previewShelf()
        assert.is_nil(p.deleted)
        UIManager:getLastShown().buttons[1][1].callback()
        assert.matches("Unlink only",UIManager:getLastShown().title)
        p.db:savePluginSetting(k,{stamp="one",file=10})
        p:syncShelfNow(true)
        assert.is_nil(p.deleted)
        p:syncShelfNow(false)
        assert.is_nil(p.deleted)
        UIManager:getLastShown().buttons[2][1].callback()
        assert.is_true(p.deleted)
    end)

    it("never removes files on preview cancellation or if membership returns after confirmation",function()
        local p=collectionPlugin()
        p:syncShelfNow(false)
        p.tracked={{book_id=1,shelf_type="regular",shelf_id=9,local_path="/one.epub",downloaded_by_grimmlink=1}}
        p.shelf_sync.managedFileStamp=function() return "one" end
        p.db:savePluginSetting(p.planned.collection.stamp_prefix.."1",{stamp="one",file=10})
        p.empty=true
        p.two_way_shelf_delete_sync=true
        p:previewShelf()
        local box=UIManager:getLastShown()
        box.buttons[2][2].callback()
        assert.is_nil(p.deleted)
        assert.is_nil(p.unlinked)
        p:syncShelfNow(false)
        local old=p.shelf_sync.prepareSyncPlan
        p.shelf_sync.prepareSyncPlan=function(self,opts)
            if not opts.preview then p.empty=false end
            return old(self,opts)
        end
        UIManager:getLastShown().buttons[2][1].callback()
        assert.is_nil(p.deleted)
        assert.matches("Removals skipped",p.result.errors[1])
    end)

    it("requires another review when the shelf changes before confirmation", function()
        local plugin = newPlugin({shelf_sync_enabled=true, sync_regular_shelf_enabled=true,
            selected_regular_shelf_id=3, refreshApiClient=function() return true end,
            requireReady=function() return true end})
        local fetches, applied = 0, nil
        plugin.api.getShelfBooks=function()
            fetches=fetches+1
            return true,{{bookId=1,bookFileId=math.min(2,fetches),title="One"}}
        end
        plugin.runAdapterRequest=function(self,work,callback) callback(work(self.api)) end
        plugin.shelf_sync={
            prepareSyncPlan=function(_,opts)
                assert.is_true(opts.preview)
                return {cleanup={download_dir="/books"},result={errors={}}}
            end,
            describePreview=function()
                return {downloads={{book_id=1,title="One"}},updates={},kb=100,unknown=0,
                    removals={{book_id=5,shelf_id=3,local_path="/shared.epub",file=false}},
                    pending={{book_id=4,shelf_id=3,id=11}}}
            end,
        }
        plugin.syncShelfNow=function(_,silent,opts) applied=opts end
        plugin:previewShelf()
        assert.is_nil(applied)
        UIManager:getLastShown().buttons[2][1].callback()
        assert.is_nil(applied)
        assert.matches("Changes detected",UIManager:getLastShown().title)
        UIManager:getLastShown().buttons[2][1].callback()
        assert.is_true(applied.reviewed)
        assert.is_truthy(applied.allow_pending({book_id=4,shelf_id=3,id=11}))
        assert.is_falsy(applied.allow_pending({book_id=4,shelf_id=3,id=12}))
        local shared = {book_id=5,shelf_id=3,local_path="/shared.epub"}
        assert.is_true(applied.allow_cleanup(shared,false))
        assert.is_false(applied.allow_cleanup(shared,true))
        assert.is_false(applied.allow_cleanup({book_id=9,shelf_id=3},false))
        assert.are.equal(2,applied._fetched_books[1].bookFileId)
        assert.are.equal(3,fetches)
    end)

    it("aborts a restore if the current place cannot be saved", function()
        local plugin = newPlugin()
        plugin.current_session = {file_hash="novel",file_path="/books/demo.epub"}
        plugin:saveReadingPoint("novel",{location="/body/8",fileFormat="EPUB"})
        plugin.applyRemoteProgress=function() error("jumped without a recovery point") end
        plugin.db.savePluginSetting=function() return false end
        plugin:showProgressHistory().buttons[1][1].callback()
        UIManager:getLastShown().buttons[1][1].callback()
        assert.matches("Restore cancelled",UIManager:getLastShown().text)
    end)

    it("registers dispatcher actions when the dispatcher is available", function()
        Dispatcher.registered_actions = {}
        local plugin = newPlugin()

        plugin:registerDispatcherActions()

        assert.are.equal("GrimmLink Sync Pending", Dispatcher.registered_actions.GrimmLinkSyncPending.title)
        assert.are.equal("GrimmLink Sync Center", Dispatcher.registered_actions.GrimmLinkSyncCenter.title)
        assert.are.equal("GrimmLink Continue Reading", Dispatcher.registered_actions.GrimmLinkContinueReading.title)
        assert.are.equal("GrimmLink Test Connection", Dispatcher.registered_actions.GrimmLinkTestConnection.title)
        assert.are.equal("GrimmLink Sync Shelf", Dispatcher.registered_actions.GrimmLinkSyncShelf.title)
    end)

    it("exposes callable system actions for SimpleUI and KOReader gestures", function()
        Dispatcher.registered_actions = {}
        local plugin = newPlugin()
        local calls = {}
        plugin.syncPendingNow = function(_, silent) calls.pending = silent == false end
        plugin.testConnection = function() calls.connection = true end
        plugin.syncShelfNow = function(_, silent) calls.shelf = silent == false end
        plugin.runAfterUiSettles = function(_, callback) callback() end
        plugin:registerDispatcherActions()

        -- SimpleUI includes registered 'none' actions; KOReader dispatches
        -- their event to the corresponding on<Event> handler.
        for _, id in ipairs({"GrimmLinkSyncPending", "GrimmLinkTestConnection", "GrimmLinkSyncShelf"}) do
            local action = Dispatcher.registered_actions[id]
            assert.are.equal("none", action.category)
            assert.are.equal(id, action.event)
            assert.is_true(action.general)
            assert.is_function(plugin["on" .. action.event])
            plugin["on" .. action.event](plugin)
        end
        assert.same({ pending = true, connection = true, shelf = true }, calls)
    end)

    it("fills missing PDF Book Information from the synced shelf", function()
        local plugin = newPlugin()
        plugin.enabled = true
        plugin.ui = {
            document = { file = "/books/Novel.pdf", is_pdf = true },
            doc_props = { language = "ja" },
        }
        plugin.db.getShelfSyncEntryByLocalPath = function(_, path)
            assert.are.equal("/books/Novel.pdf", path)
            return { remote_series_name = "Novel", remote_series_number = 2.5, remote_language = "th" }
        end
        plugin.ensureMainMenuRegistered = function() end
        plugin.scheduleOpenDocumentSession = function() end

        plugin:onReaderReady()
        assert.same({ series = "Novel", series_index = 2.5, language = "ja" }, plugin.ui.doc_props)
        plugin.ui.doc_props = {}
        plugin:onReaderReady()
        assert.same({ series = "Novel", series_index = 2.5, language = "th" }, plugin.ui.doc_props)
    end)

    it("displays shelf PDF series from the Library Book Information hook", function()
        local plugin = newPlugin()
        plugin.enabled = true
        local path = "/sdcard/Books/Novel.pdf"
        local props = { language = "ja" }
        local displayed
        plugin.ui.bookinfo = {
            getDocProps = function() return props end,
            show = function(_, _, merged) displayed = merged end,
        }
        plugin.db.getShelfSyncEntryByLocalPath = function(_, file_path, prefer_metadata)
            assert.are.equal(path, file_path)
            assert.is_true(prefer_metadata)
            return { remote_series_name = "Novel", remote_series_number = 2.5, remote_language = "th" }
        end
        plugin:installShelfBookInfoHook()
        plugin.ui.bookinfo:show(path)
        assert.same({ series = "Novel", series_index = 2.5, language = "ja" }, displayed)
        assert.same({ language = "ja" }, props)
    end)

    it("invalidates SimpleUI and broadcasts metadata changes on a metadata-only resync", function()
        local plugin = newPlugin()
        local module_name = "features/library/sui_foldercovers"
        local original = package.loaded[module_name]
        local broadcast = UIManager.broadcastEvent
        local calls = {}
        package.loaded[module_name] = {
            invalidateItemTableCache = function() calls[#calls + 1] = "invalidate" end,
        }
        UIManager.broadcastEvent = function(_, event) calls[#calls + 1] = event.handler end
        plugin:_broadcastSyncResult({ synced = 0, deleted = 0, bookinfo_cache_updated = true })
        package.loaded[module_name] = original
        UIManager.broadcastEvent = broadcast
        assert.same({ "invalidate", "onBookMetadataChanged" }, calls)
    end)

    it("starts a session after reader UI settles when a document is ready", function()
        local plugin = newPlugin()
        local menu_registered = 0
        local settled_calls = 0
        local start_calls = 0
        local debug_triggers = {}

        plugin.ensureMainMenuRegistered = function()
            menu_registered = menu_registered + 1
            return true
        end
        plugin.scheduleOpenDocumentSession = function(_, reason)
            settled_calls = settled_calls + 1
            assert.are.equal("reader_ready", reason)
            plugin:startSession()
            plugin:processDeviceDebugCommandFile(reason)
        end
        plugin.startSession = function()
            start_calls = start_calls + 1
        end
        plugin.processDeviceDebugCommandFile = function(_, trigger)
            debug_triggers[#debug_triggers + 1] = trigger
        end

        plugin:onReaderReady()

        assert.are.equal(1, menu_registered)
        assert.are.equal(1, settled_calls)
        assert.are.equal(1, start_calls)
        assert.are.same({ "reader_ready" }, debug_triggers)
    end)

    it("retries reader ready when the document arrives later", function()
        local plugin = newPlugin()
        local document = plugin.ui.document
        plugin.ui.document = nil
        local queue = {}
        local original = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, _, callback) queue[#queue + 1] = callback end
        local started = 0
        plugin.startSession = function() started = started + 1 end
        plugin.processDeviceDebugCommandFile = function() end
        plugin:onReaderReady()
        assert.are.equal(1, #queue)
        table.remove(queue, 1)()
        assert.are.equal(0, started)
        plugin.ui.document = document
        table.remove(queue, 1)()
        UIManager.scheduleIn = original
        assert.are.equal(1, started)
    end)

    it("ends sessions with close and suspend lifecycle reasons", function()
        local plugin = newPlugin()
        local reasons = {}
        plugin.endSession = function(_, opts)
            reasons[#reasons + 1] = opts and opts.reason or nil
        end

        plugin:onCloseDocument()
        plugin:onSuspend()

        assert.are.same({ "close", "suspend" }, reasons)
    end)

    it("queues and schedules metadata sync when annotations change", function()
        local plugin = newPlugin({
            enabled = true,
            metadata_sync_enabled = true,
        })
        local queued_reasons = {}
        local scheduled = {}
        plugin.runAfterUiSettles = function(_, callback)
            callback()
        end
        plugin.extractAndQueueCurrentMetadata = function(_, reason)
            queued_reasons[#queued_reasons + 1] = reason
            return { queued = { queued = 1 } }
        end
        plugin.isOnline = function()
            return true
        end
        plugin.schedulePendingSync = function(_, label, delay, opts)
            scheduled = {
                label = label,
                delay = delay,
                opts = opts,
            }
        end

        plugin:onAnnotationsModified()

        assert.are.same({ "annotations-modified" }, queued_reasons)
        assert.are.equal("annotations modified metadata sync", scheduled.label)
        assert.are.equal(0.75, scheduled.delay)
        assert.are.equal(20, scheduled.opts.metadata_limit)
    end)

    it("schedules the end-of-book Reading Completion prompt from the current session context", function()
        local plugin = newPlugin()
        local context = {
            file_hash = "hash-end",
            file_path = "/books/end.epub",
            book_id = 11,
            book_file_id = 12,
        }
        local snapshot = { percentage = 100, currentPage = 100, totalPages = 100 }
        local captured = nil
        plugin.current_session = { file_hash = context.file_hash }
        plugin.getReadingCompletionContext = function()
            return context
        end
        plugin.getCurrentProgressSnapshot = function(_, file_hash, file_path, book_id, book_file_id)
            assert.are.equal(context.file_hash, file_hash)
            assert.are.equal(context.file_path, file_path)
            assert.are.equal(context.book_id, book_id)
            assert.are.equal(context.book_file_id, book_file_id)
            return snapshot
        end
        plugin.scheduleReadingCompletionPrompt = function(_, prompt_context, prompt_snapshot, opts)
            captured = {
                context = prompt_context,
                snapshot = prompt_snapshot,
                opts = opts,
            }
        end

        plugin:onEndOfBook()

        assert.are.same(context, captured.context)
        assert.are.same(snapshot, captured.snapshot)
        assert.are.equal("end_of_book", captured.opts.prompt_source)
        assert.is_true(captured.opts.wait_for_koreader_end_dialog)
    end)

    it("runs resume network work and optional shelf sync after configured delays", function()
        local plugin = newPlugin({
            auto_sync_shelf_on_resume = true,
            sync_on_network_connected = false,
        })
        local delays = {}
        local refresh_calls = 0
        local shelf_silent = nil
        local debug_triggers = {}
        plugin.scheduleOpenDocumentSession = function() end
        plugin.startSession = function() end
        plugin.ensureMainMenuRegistered = function() return true end
        plugin.refreshApiClient = function()
            refresh_calls = refresh_calls + 1
            return true
        end
        plugin.syncShelfNow = function(_, silent)
            shelf_silent = silent
        end
        plugin.processDeviceDebugCommandFile = function(_, trigger)
            debug_triggers[#debug_triggers + 1] = trigger
        end

        local original_schedule = UIManager.scheduleIn
        UIManager.scheduleIn = function(_, delay, callback)
            delays[#delays + 1] = delay
            callback()
        end
        plugin:onResume()
        UIManager.scheduleIn = original_schedule

        assert.are.same({ 1.0, 4.0 }, delays)
        assert.are.equal(1, refresh_calls)
        assert.is_true(shelf_silent)
        assert.are.same({ "resume" }, debug_triggers)
    end)

    it("processes device debug commands at the end of init", function()
        local plugin = newPlugin()
        plugin.scheduleOpenDocumentSession = function() end
        local debug_triggers = {}
        plugin.ensureMainMenuRegistered = function() return true end
        plugin.installSettingsTab = function() end
        plugin.registerFileManagerHoldActions = function() end
        plugin.refreshApiClient = function() return true end
        plugin.syncFirstRunSetupState = function() end
        plugin.maybeCheckForUpdatesOnStartup = function() end
        plugin.maybePromptFirstRunSetup = function() end
        plugin.processDeviceDebugCommandFile = function(_, trigger)
            debug_triggers[#debug_triggers + 1] = trigger
        end

        plugin:init()
        assert.are.same({ "init" }, debug_triggers)
    end)

    it("clears cached tab items on teardown", function()
        local plugin = newPlugin()
        local clear_calls = 0
        plugin.clearTabItemsCache = function()
            clear_calls = clear_calls + 1
        end

        plugin:onTeardown()

        assert.are.equal(1, clear_calls)
    end)

    it("shows metadata preview with counts and pending metadata total", function()
        local plugin = newPlugin()
        plugin.db.pending_metadata_items = {
            { id = 1, file_hash = "a", item_type = "rating", dedupe_key = "a:rating" },
            { id = 2, file_hash = "a", item_type = "annotation", dedupe_key = "a:annotation:x" },
        }
        plugin.extractMetadataForContext = function()
            return {
                rating = { raw = 3, normalized = 6 },
                highlights = { { text = "h1" }, { text = "h2" } },
                bookmarks = { { page = 1 } },
                counts = {
                    rating_present = true,
                    highlights_count = 2,
                    notes_count = 1,
                    bookmarks_count = 1,
                },
            }
        end

        plugin:showMetadataPreview()
        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.is_true(type(dialog.text) == "string")
        assert.is_true(dialog.text:find("Metadata Preview", 1, true) ~= nil)
        assert.is_true(dialog.text:find("Pending metadata: 2", 1, true) ~= nil)
    end)

    it("shows a message when manual metadata sync is disabled", function()
        local plugin = newPlugin({
            metadata_sync_enabled = false,
        })
        local last_message = nil
        local sync_called = false
        plugin.showMessage = function(_, text)
            last_message = text
        end
        plugin.syncPendingMetadata = function()
            sync_called = true
            return 0, 0
        end

        plugin:syncMetadataNow()

        assert.are.equal("Metadata sync is disabled", last_message)
        assert.is_false(sync_called)
    end)

    it("runs only metadata in the background and distinguishes queued receipts from success", function()
        local pending, dispatch, message = {}
        local plugin = newPlugin({
            metadata_sync_enabled = true,
            canRunAdapterTask = function() return true end,
            runAfterUiSettles = function(_, work) pending[#pending+1] = work end,
            runAdapterRequest = function(_, work, cb) dispatch = {work = work, cb = cb} end,
            showMessage = function(_, msg) message = msg end,
            extractAndQueueCurrentMetadata = function() return { queued = { queued = 1 } } end,
            syncPendingProgress = function() error("unexpected progress") end,
        })
        plugin.db.pending_metadata_items = {{
            id = 1, file_hash = "h", book_id = 12, item_type = "rating", dedupe_key = "h:rating:7",
            payload_json = json.encode({rating = 7, ratingScale = 10}),
        }}
        plugin.api.submitMetadataBatch = function(api, body)
            local ok, code, data = api:request("POST", "/metadata", body)
            return ok, data, code
        end
        plugin:syncMetadataNow()
        assert.matches("Metadata Sync", UIManager:getLastShown().title)
        assert.is_nil(dispatch)
        table.remove(pending, 1)()
        table.remove(pending, 1)()
        dispatch.cb(dispatch.work({ request = function(_, method, path, body)
            assert.are.equal(7, body.rating.value)
            return true, 202, {status = "queued"}
        end }))
        assert.is_nil(message)
        assert.are.equal(1, #plugin.db.pending_metadata_items)
        assert.matches("Notes, bookmarks and ratings", UIManager:getLastShown().title)
        table.remove(pending, 1)()
        dispatch.cb(dispatch.work({ request = function()
            return true, 200, {push = {results = {rating = {dedupeKey = "h:rating:7", status = "SUCCESS"}}}}
        end }))
        assert.matches("Queued on Adapter: 0", message)
        assert.matches("Synced: 1", message)
        assert.are.equal(0, #plugin.db.pending_metadata_items)
        assert.is_nil(plugin._pending_job)
    end)

    it("repairs missing details in a paired create receipt before clearing the queue", function()
        local p = newPlugin({metadata_sync_enabled=true, refreshApiClient=function() return true end})
        p.api.device_token = "reader"
        local ctx = {file_hash = "repair", book_id = 12, file_path = "/books/demo.pdf"}
        p:queueMetadataFromContext(ctx, {bookmarks={{page=5, text="quote", notes="keep me"}}}, "test")
        local key = p.db.pending_metadata_items[1].dedupe_key
        local calls = 0
        p.api.submitMetadataBatch = function(_, body)
            calls = calls + 1
            local push = {results={bookmarks={{status="SUCCESS", dedupeKey=key}}}}
            if body.cursor then
                assert.are.equal("keep me",body.bookmarks[1].notes)
                assert.is_nil(body.rating)
                if calls == 2 then return false, {status="queued"}, 202 end
                return true, {push=push, pull={ok=true,items={}}}, 200
            end
            return true, {push=push,pull={ok=true,nextCursor="2026-12-17T01:01:01Z",items={{
                type="bookmark",dedupeKey=key,payload={title="quote",page=5,notes=function() end}
            }}}},200
        end
        assert.are.equal(0, (p:syncPendingMetadata(true)))
        assert.are.equal(1,#p.db.pending_metadata_items)
        assert.are.equal(1,(p:syncPendingMetadata(true)))
        assert.are.equal(4,calls)
        assert.are.equal(0,#p.db.pending_metadata_items)
    end)

    it("keeps JSON nulls out of SQLite when recording imported metadata", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_hash = "nulls", file_path = "/books/demo.pdf", book_id = 70 }
        local null = function() end
        plugin.ui.document.file = ctx.file_path
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        local record = plugin.db.markRemoteMetadataItemApplied
        plugin.db.markRemoteMetadataItemApplied = function(db, row)
            for _, value in pairs(row) do
                if type(value) == "function" then error("cannot bind null sentinel") end
            end
            return record(db, row)
        end
        local item = { type = "bookmark", dedupeKey = "webkey", bookId = null, bookFileId = null,
            payloadJson = null, payload = { title = "bookmark", page = 3 } }
        assert.are.equal(1, plugin:applyPulledMetadataItems(ctx, {item}).applied)
        assert.is_true(plugin.db:isRemoteMetadataItemApplied(ctx.file_hash, "bookmark", "webkey"))
        assert.are.equal(0, plugin:queueMetadataFromContext(ctx, plugin:extractMetadataForContext(ctx), "close").queued)
    end)

    it("keeps the cursor when the import history cannot be persisted", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_hash = "retry", file_path = "/books/demo.pdf", book_id = 70 }
        plugin.ui.document.file = ctx.file_path
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        plugin.db.markRemoteMetadataItemApplied = function() return false end
        local result = plugin:processMetadataPullResponse(ctx, {
            items = {{ type = "bookmark", dedupeKey = "web", payload = { page = 2 } }},
            nextCursor = "2026-12-16T00:00:00Z",
        }, 200, true)
        assert.are.equal(1, result.failed)
        assert.is_false(result.cursor_saved)
    end)

    it("defers remote edits while the same local note is waiting for delivery", function()
        local plugin = newPlugin({ metadata_sync_enabled = true })
        local ctx = { file_path = "/books/demo.epub", file_hash = "h", book_id = 12 }
        plugin.ui.document.file = ctx.file_path
        plugin.ui.doc_settings = newDocSettings({ annotations = {} })
        plugin.db.pendingMetadataPayload = function(_, hash, kind, key)
            if hash == "h" and kind == "annotation" and key == "h1" then return "pending" end
        end
        local result = plugin:processMetadataPullResponse(ctx, {
            items = {{ type = "annotation", dedupeKey = "h1", payload = { note = "older" } }},
            nextCursor = "2026-12-16T00:00:00Z",
        }, 200, true)
        assert.are.equal(1, result.deferred)
        assert.is_false(result.cursor_saved)
        assert.are.equal(0, #plugin.ui.doc_settings._store.annotations)
    end)

    it("shows progress/result messages for manual metadata sync", function()
        local plugin = newPlugin({
            metadata_sync_enabled = true,
        })
        plugin.db.pending_metadata_items = {
            { id = 1, file_hash = "a", item_type = "rating", dedupe_key = "a:rating" },
        }
        local messages = {}
        plugin.showMessage = function(_, text)
            messages[#messages + 1] = text
        end
        plugin.extractAndQueueCurrentMetadata = function()
            return {
                queued = {
                    queued = 2,
                    failed = 1,
                },
            }
        end
        plugin.syncPendingMetadata = function(_, silent)
            assert.is_true(silent)
            return 1, 0
        end

        plugin:syncMetadataNow()

        assert.is_true(#messages >= 2)
        assert.are.equal("Syncing metadata...", messages[1])
        assert.is_true(messages[#messages]:find("Metadata sync result", 1, true) ~= nil)
    end)

    it("opens manual path input directly for magic folder selection", function()
        local plugin = newPlugin({
            download_dir = "/sdcard/koreader",
        })

        plugin:showMagicDirectoryInputChooser(function() end)
        local input_dialog = UIManager.getLastShown()
        assert.is_not_nil(input_dialog)
        assert.are.equal("Magic Download Directory", input_dialog.title)
        assert.is_true(type(input_dialog.input) == "string" and input_dialog.input ~= "")
    end)

    it("auto-creates default magic directory when enabling separate mode without manual selection", function()
        local plugin = newPlugin({
            download_dir = "/sdcard/koreader/Book",
            magic_download_dir = "",
            use_separate_magic_download_dir = false,
        })
        local chooser_called = false
        local confirm_called = 0
        local saved_magic = nil
        local saved_enabled = nil

        plugin.validateMagicDownloadDirectory = function(_, path_value)
            return true, path_value
        end
        plugin.showMagicDirectoryInputChooser = function()
            chooser_called = true
        end
        plugin.showConfirmAction = function(_, _, _, _)
            confirm_called = confirm_called + 1
        end
        plugin.saveSetting = function(self, key, value)
            if key == "magic_download_dir" then
                saved_magic = value
                self.magic_download_dir = value
            elseif key == "use_separate_magic_download_dir" then
                saved_enabled = value
                self.use_separate_magic_download_dir = value
            end
            return true
        end

        plugin:enableSeparateMagicDownloadDirectory()

        assert.is_false(chooser_called)
        assert.are.equal("/sdcard/koreader/Book/Magic_Shelf", saved_magic)
        assert.is_true(saved_enabled)
        assert.are.equal(1, confirm_called)
    end)

    it("auto default magic directory follows resolved shared Book directory", function()
        local plugin = newPlugin({
            download_dir = "",
            magic_download_dir = "",
            use_separate_magic_download_dir = false,
        })
        local saved_magic = nil

        plugin.shelf_sync = {
            resolveDownloadDir = function(_, configured)
                assert.are.equal("", configured)
                return "/storage/emulated/0/koreader/Book"
            end,
        }
        plugin.validateMagicDownloadDirectory = function(_, path_value)
            return true, path_value
        end
        plugin.saveSetting = function(self, key, value)
            if key == "magic_download_dir" then
                saved_magic = value
                self.magic_download_dir = value
            elseif key == "use_separate_magic_download_dir" then
                self.use_separate_magic_download_dir = value
            end
            return true
        end
        plugin.showConfirmAction = function() end

        plugin:setSeparateMagicDownloadDirectoryDefault()

        assert.are.equal("/storage/emulated/0/koreader/Book/Magic_Shelf", saved_magic)
    end)

    it("does not append Magic_Shelf twice when download dir already points to magic shelf", function()
        local plugin = newPlugin({
            download_dir = "/sdcard/koreader/Book/Magic_shelf",
            magic_download_dir = "",
            use_separate_magic_download_dir = false,
        })
        local saved_magic = nil
        plugin.validateMagicDownloadDirectory = function(_, path_value)
            return true, path_value
        end
        plugin.saveSetting = function(self, key, value)
            if key == "magic_download_dir" then
                saved_magic = value
                self.magic_download_dir = value
            elseif key == "use_separate_magic_download_dir" then
                self.use_separate_magic_download_dir = value
            end
            return true
        end
        plugin.showConfirmAction = function() end

        plugin:setSeparateMagicDownloadDirectoryDefault()

        assert.are.equal("/sdcard/koreader/Book/Magic_shelf", saved_magic)
    end)

    it("collapses repeated trailing Magic_Shelf segments in auto default path", function()
        local plugin = newPlugin({
            download_dir = "/sdcard/koreader/Book/Magic_shelf/Magic_Shelf/Magic_shelf",
            magic_download_dir = "",
            use_separate_magic_download_dir = false,
        })
        local saved_magic = nil
        plugin.validateMagicDownloadDirectory = function(_, path_value)
            return true, path_value
        end
        plugin.saveSetting = function(self, key, value)
            if key == "magic_download_dir" then
                saved_magic = value
                self.magic_download_dir = value
            elseif key == "use_separate_magic_download_dir" then
                self.use_separate_magic_download_dir = value
            end
            return true
        end
        plugin.showConfirmAction = function() end

        plugin:setSeparateMagicDownloadDirectoryDefault()

        assert.are.equal("/sdcard/koreader/Book/Magic_shelf", saved_magic)
    end)

    it("uses resolved shared dir when moving Magic Shelf files back in auto mode", function()
        local plugin = newPlugin({
            download_dir = "",
            magic_download_dir = "/sdcard/koreader/Book/Magic_Shelf",
        })
        local captured_shared_dir = nil
        local captured_opts = nil
        plugin.shelf_sync = {
            resolveDownloadDir = function(_, configured)
                assert.are.equal("", configured)
                return "/sdcard/koreader/Book"
            end,
            moveMagicShelfFilesBackToSharedDirectory = function(_, shared_dir, opts)
                captured_shared_dir = shared_dir
                captured_opts = opts
                return { moved = 0, skipped = 0, failed = 0, shared = 0, sidecar_warnings = 0, errors = {} }
            end,
        }
        plugin.showMagicMoveSummary = function() end

        plugin:moveMagicShelfFilesBackToSharedDirectory()

        assert.are.equal("/sdcard/koreader/Book", captured_shared_dir)
        assert.are.equal("/sdcard/koreader/Book", captured_opts.download_dir)
        assert.are.equal("/sdcard/koreader/Book/Magic_Shelf", captured_opts.magic_dir)
    end)

    it("uses resolved shared dir when moving Magic Shelf files to magic folder in auto mode", function()
        local plugin = newPlugin({
            download_dir = "",
            magic_download_dir = "/sdcard/koreader/Book/Magic_Shelf",
        })
        local captured_target_dir = nil
        local captured_opts = nil
        plugin.shelf_sync = {
            resolveDownloadDir = function(_, configured)
                assert.are.equal("", configured)
                return "/sdcard/koreader/Book"
            end,
            moveMagicShelfFilesToDirectory = function(_, target_dir, opts)
                captured_target_dir = target_dir
                captured_opts = opts
                return { moved = 0, skipped = 0, failed = 0, shared = 0, sidecar_warnings = 0, errors = {} }
            end,
        }
        plugin.showMagicMoveSummary = function() end

        plugin:moveMagicShelfFilesToMagicDirectory()

        assert.are.equal("/sdcard/koreader/Book/Magic_Shelf", captured_target_dir)
        assert.are.equal("/sdcard/koreader/Book", captured_opts.shared_dir)
        assert.are.equal("/sdcard/koreader/Book", captured_opts.download_dir)
    end)

    it("executes every library and reader menu leaf in isolation with paired and KOSync accounts", function()
        local seen = {}
        local function fixture(paired, reading)
            local p = newPlugin({
                download_dir = "/books", shelf_sync_enabled = true, metadata_sync_enabled = true,
                current_session = reading and {file_path="/books/demo.epub", file_hash="hash", book_id=123} or nil,
                isDirectory = function() return true end, ensureDirectoryExists = function() return true end,
                isDirectoryWritable = function() return true end, writeJsonFile = function() return true end,
                runAdapterTask = function(_, work, done) done(true, work()) end,
                getAvailableDiskBytes = function() return 0 end,
                runAfterUiSettles = function(_, work) work() end,
            })
            p.db.getAllShelfSyncEntries = function() return {} end
            if paired then
                p.password = ""
                p.reader_grant = {url=p.server_url, account=p.username, token="glr_test"}
            end
            local dispatched = false
            -- Stop at the boundary before network activity, file writes or document changes.
            for _, method in ipairs({
                "exportDebugInfo", "exportSettingsBackup", "exportLocalDiagnosticsBundle",
                "checkForUpdates", "syncShelfNow", "showContinueReading",
                "startProgressPull", "syncPendingNow", "startRemoteMetadataPullAsync",
                "matchBookByPath", "syncMetadataNow", "extractAndQueueCurrentMetadata",
            }) do
                assert.is_function(p[method], method)
                p[method] = function() dispatched = true end
            end
            return p, function() return dispatched end
        end
        for _, paired in ipairs({false, true}) do
            for _, reading in ipairs({false, true}) do
                local function visit(items, path, indexes)
                    local siblings = {}
                    for index, item in ipairs(items) do
                        local label = getMenuItemText(item)
                        assert.is_string(label)
                        local name = path .. "/" .. label
                        assert.is_nil(siblings[label], name)
                        siblings[label] = true
                        indexes[#indexes + 1] = index
                        if item.sub_item_table then
                            assert.is_nil(item.callback, name)
                            assert.is_true(#item.sub_item_table > 0, name)
                            visit(item.sub_item_table, name, indexes)
                        else
                            local p, dispatched = fixture(paired, reading)
                            local node = {sub_item_table=p:buildTabItems()}
                            for _, i in ipairs(indexes) do node = node.sub_item_table[i] end
                            assert.is_function(node.callback, name)
                            if node.enabled_func then node.enabled_func() end
                            local before = node.checked_func and node.checked_func()
                            UIManager.reset()
                            local ok, err = pcall(node.callback)
                            assert.is_true(ok, name .. " " .. tostring(err))
                            assert.is_true(dispatched() or UIManager.getLastShown() ~= nil
                                or (node.checked_func ~= nil and node.checked_func() ~= before), name)
                            seen[name] = true
                        end
                        indexes[#indexes] = nil
                    end
                end
                local p = fixture(paired, reading)
                visit(p:buildTabItems(), "", {})
            end
        end
        local count = 0
        for _ in pairs(seen) do count = count + 1 end
        assert.are.equal(85, count)
    end)

    it("rebuilds the dedicated tab without duplicating it or switching plugin instances", function()
        local name = "apps/filemanager/filemanagermenu"
        local original = package.loaded[name]
        local class = {}
        package.loaded[name] = class
        local fm = {tab_item_table={{text="Tools"}}}
        local p = newPlugin({ui={menu=fm}, settings_tab_enabled=true})
        p:installSettingsTab()
        class.setUpdateItemTable(fm)
        local other = newPlugin({ui={menu={}}, settings_tab_enabled=false})
        other:installSettingsTab()
        package.loaded[name] = original
        assert.are.equal(2, #fm.tab_item_table)
        p.current_session = {file_hash="file", file_path="file.epub"}
        class.setUpdateItemTable(fm)
        assert.are.equal(2, #fm.tab_item_table)
        assert.are.equal("Sync Reading Progress", fm.tab_item_table[1][1].text)
        p.settings_tab_enabled = false
        class.setUpdateItemTable(fm)
        assert.are.equal(1, #fm.tab_item_table)
        assert.are.equal("Tools", fm.tab_item_table[1].text)
    end)

    it("opens the right actions before matching and after a session changes", function()
        local plugin = newPlugin()
        local menu = {}
        plugin:addToMainMenu(menu)
        local entry = menu.grimmlink
        assert.are.equal("My Shelves", getMenuItemText(entry.sub_item_table[1]))
        plugin.shelf_sync_enabled = true
        assert.are.equal("Sync Shelves", getMenuItemText(entry.sub_item_table[1]))
        plugin.current_session = { file_path = "/books/demo.epub", file_hash = "new-book" }
        assert.are.equal("Sync Reading Progress", entry.sub_item_table_func()[1].text)
        assert.are.equal("Sync Reading Progress", plugin:buildTabItems()[1].text)
        plugin.current_session = nil
        assert.are.equal("Sync Shelves", getMenuItemText(plugin:buildTabItems()[1]))
    end)

    it("shows connection and settings items in the restructured menu", function()
        local plugin = newPlugin()
        local menu = {}
        plugin:addToMainMenu(menu)

        local top = menu.grimmlink.sub_item_table
        assert.are.equal(4, #top)
        assert.is_nil(findMenuItem(top, "Sync Pending Now"))
        local advanced_menu = findMenuItem(top, "Settings")
        local settings = advanced_menu.sub_item_table
        assert.are.equal(5, #settings)
        local advanced = findMenuItem(settings, "Advanced").sub_item_table
        assert.is_not_nil(findMenuItem(advanced, "Diagnostics"))
        local connection = findMenuItem(settings, "Connection").sub_item_table
        assert.is_not_nil(findMenuItem(connection, "Pair Device"))
        assert.is_not_nil(findMenuItem(connection, "KOSync Login"))
        local extra = findMenuItem(connection, "Advanced KOSync Settings").sub_item_table
        assert.is_not_nil(findMenuItem(extra, "First Run Setup Wizard"))
        assert.is_not_nil(findMenuItem(extra, "Setup Connection"))
        assert.is_not_nil(findMenuItem(extra, "KOSync password"))
        assert.is_nil(findMenuItem(connection, "Test Connection"))
        local backup = findMenuItem(settings, "Backup & Updates").sub_item_table
        assert.is_nil(findMenuItem(backup, "Run First Setup Wizard"))
        assert.is_not_nil(findMenuItem(backup, "Export Settings Backup"))
        assert.is_not_nil(findMenuItem(backup, "Restore Settings Backup"))
        local device = findMenuItem(connection, "Device Identity").sub_item_table
        assert.is_not_nil(findMenuItemByContains(device, "Device Name:"))
        assert.is_not_nil(findMenuItemByContains(device, "Device ID:"))
        local tracking = findMenuItem(settings, "Progress & Tracking").sub_item_table
        assert.is_not_nil(findMenuItem(tracking, "Check Progress on Open"))
        assert.is_not_nil(findMenuItem(tracking, "Send Progress on Close"))
        local metadata = findMenuItem(tracking, "Metadata").sub_item_table
        assert.is_nil(findMenuItem(metadata, "Preview Metadata"))
        local network = findMenuItem(tracking, "Network").sub_item_table
        assert.is_not_nil(findMenuItem(network, "E-reader Friendly Mode"))
        local shelf_menu = findMenuItem(advanced_menu.sub_item_table, "Shelf Sync")
        assert.is_not_nil(shelf_menu)
        local download_settings = findMenuItem(shelf_menu.sub_item_table, "Download Settings")
        assert.is_not_nil(download_settings)

        local shelf_dir_item = findMenuItem(download_settings.sub_item_table, "Shelf Sync Download Directory")
        assert.is_not_nil(shelf_dir_item)
        assert.is_nil(shelf_dir_item.checked_func)
        assert.is_nil(findMenuItemByContains(shelf_dir_item.sub_item_table, "Current:"))
        assert.is_true(findMenuItem(shelf_dir_item.sub_item_table, "Default (Auto)").checked_func())
        assert.is_not_nil(findMenuItem(shelf_dir_item.sub_item_table, "Default (Auto)"))
        assert.is_not_nil(findMenuItem(shelf_dir_item.sub_item_table, "Edit folder path"))

        local separate_magic_item = findMenuItemByContains(download_settings.sub_item_table, "Separate magic shelf folder:")
        assert.is_not_nil(separate_magic_item)
        assert.is_not_nil(findMenuItem(separate_magic_item.sub_item_table, "Turn ON"))
        assert.is_not_nil(findMenuItem(separate_magic_item.sub_item_table, "Default (Auto)"))
        assert.is_not_nil(findMenuItem(separate_magic_item.sub_item_table, "Edit folder path"))
    end)

    it("saves configured device identity with normalized display text", function()
        local plugin = newPlugin()
        local message_count = 0

        plugin.showTextInput = function(_, title, current_value, _, _, on_save)
            if title == "Device Name" then
                assert.are.equal("KOReader", current_value)
                on_save("  Kindle   PW5  ")
            elseif title == "Device ID" then
                assert.are.equal("device-1", current_value)
                on_save("  kindle-pw5-main  ")
            else
                error("unexpected input title: " .. tostring(title))
            end
        end
        plugin.showMessage = function()
            message_count = message_count + 1
        end

        plugin:configureDeviceName()
        plugin:configureDeviceId()

        assert.are.equal("Kindle PW5", plugin.device_name)
        assert.are.equal("kindle-pw5-main", plugin.device_id)
        assert.are.equal("Kindle PW5", plugin.db.settings.device_name)
        assert.are.equal("kindle-pw5-main", plugin.db.settings.device_id)
        assert.are.equal(2, message_count)
    end)

    it("applies E-reader Friendly Mode as a conservative network preset", function()
        local plugin = newPlugin({
            offline_queue_enabled = false,
            ask_wifi_before_sync = false,
            sync_on_network_connected = false,
            network_sync_cooldown_seconds = 10,
            auto_sync_shelf_on_resume = true,
            auto_pull_on_open = false,
            auto_push_on_close = false,
        })
        local messages = {}
        plugin.showMessage = function(_, text)
            messages[#messages + 1] = text
        end

        assert.are.equal("Custom", plugin:getNetworkModeLabel())
        plugin:applyEreaderFriendlyMode()

        assert.is_true(plugin.offline_queue_enabled)
        assert.is_true(plugin.ask_wifi_before_sync)
        assert.is_true(plugin.sync_on_network_connected)
        assert.are.equal(300, plugin.network_sync_cooldown_seconds)
        assert.is_false(plugin.auto_sync_shelf_on_resume)
        assert.is_true(plugin.auto_pull_on_open)
        assert.is_true(plugin.auto_push_on_close)
        assert.is_true(plugin:isEreaderFriendlyModeActive())
        assert.are.equal("E-reader Friendly", plugin:getNetworkModeLabel())
        assert.are.equal(true, plugin.db.settings.e_reader_friendly_mode)
        assert.are.equal("E-reader Friendly Mode enabled", messages[1])

        plugin:disableEreaderFriendlyMode()

        assert.is_false(plugin.e_reader_friendly_mode)
        assert.is_false(plugin:isEreaderFriendlyModeActive())
        assert.are.equal("Custom", plugin:getNetworkModeLabel())
        assert.is_true(plugin.sync_on_network_connected)
        assert.are.equal(false, plugin.db.settings.e_reader_friendly_mode)
    end)

    it("asks to move files back and disables separate magic folder after confirmation", function()
        local plugin = newPlugin({
            use_separate_magic_download_dir = true,
        })
        local confirm_calls = 0
        plugin.showConfirmAction = function(_, _message, _ok_text, on_confirm)
            confirm_calls = confirm_calls + 1
            assert.is_true(plugin.use_separate_magic_download_dir)
            on_confirm()
        end

        plugin:disableSeparateMagicDownloadDirectory()

        assert.is_false(plugin.use_separate_magic_download_dir)
        assert.are.equal(1, confirm_calls)
    end)

    it("shows Turn OFF action in separate magic submenu when already enabled", function()
        local plugin = newPlugin({
            use_separate_magic_download_dir = true,
        })
        local menu = {}
        plugin:addToMainMenu(menu)
        local top = menu.grimmlink.sub_item_table
        local advanced_menu = findMenuItem(top, "Settings")
        assert.is_not_nil(advanced_menu)
        local shelf_menu = findMenuItem(advanced_menu.sub_item_table, "Shelf Sync")
        assert.is_not_nil(shelf_menu)
        local download_settings = findMenuItem(shelf_menu.sub_item_table, "Download Settings")
        assert.is_not_nil(download_settings)
        local separate_magic_item = findMenuItemByContains(download_settings.sub_item_table, "Separate magic shelf folder:")
        assert.is_not_nil(separate_magic_item)
        assert.is_not_nil(findMenuItem(separate_magic_item.sub_item_table, "Turn OFF"))
    end)

    it("shows planning batch size control in shelf sync behavior settings", function()
        local plugin = newPlugin()
        local menu = {}
        plugin:addToMainMenu(menu)

        local top = menu.grimmlink.sub_item_table
        local advanced_menu = findMenuItem(top, "Settings")
        assert.is_not_nil(advanced_menu)
        local shelf_menu = findMenuItem(advanced_menu.sub_item_table, "Shelf Sync")
        assert.is_not_nil(shelf_menu)
        local behavior_menu = findMenuItem(shelf_menu.sub_item_table, "Sync Behavior")
        assert.is_not_nil(behavior_menu)

        local found = false
        for _, item in ipairs(behavior_menu.sub_item_table or {}) do
            local text = getMenuItemText(item)
            if type(text) == "string" and text:find("Planning Batch Size", 1, true) then
                found = true
                break
            end
        end
        assert.is_true(found)
    end)

    it("hides reader-sync actions in top menu when no active reading session", function()
        local plugin = newPlugin()
        local menu = {}
        plugin:addToMainMenu(menu)
        local top = menu.grimmlink.sub_item_table
        local sync_item = findMenuItem(top, "Sync Reading Progress")
        local bookmark_item = findMenuItem(top, "Pull Web Bookmarks")
        local status_item = findMenuItem(top, "Reading Status")
        local advanced_item = findMenuItem(top, "Advanced Sync")
        assert.is_nil(sync_item)
        assert.is_nil(bookmark_item)
        assert.is_nil(status_item)
        assert.is_nil(advanced_item)
    end)

    it("shows reader-sync actions in top menu during active reading session", function()
        local plugin = newPlugin()
        plugin.current_session = {
            file_path = "/books/demo.epub",
            book_id = 123,
        }
        local menu = {}
        plugin:addToMainMenu(menu)
        local top = menu.grimmlink.sub_item_table
        assert.are.equal(4, #top)
        assert.is_not_nil(findMenuItem(top, "Sync Reading Progress"))
        assert.is_not_nil(findMenuItem(top, "Settings"))
        assert.is_not_nil(findMenuItem(top, "Sync Center"))
        local book = findMenuItem(top, "This Book").sub_item_table
        assert.is_not_nil(findMenuItem(book, "Progress History"))
        assert.is_not_nil(findMenuItem(book, "Reading Status"))
        local notes = findMenuItem(book, "Notes & Bookmarks").sub_item_table
        assert.is_not_nil(findMenuItem(notes, "Pull Web Bookmarks"))
        assert.is_not_nil(findMenuItem(notes, "Repair Metadata"))
    end)

    it("uses a single local Sync Center with contextual actions and a diagnostic connection test", function()
        local called = {}
        local p = newPlugin({
            shelf_sync_enabled = true,
            startPendingSync = function(_, options) called.queue = options or true end,
            testConnection = function(_, diagnostics) called.diagnostics = diagnostics end,
            previewShelf = function() called.preview = true end,
            showMyShelves = function() called.shelves = true end,
            retryFailedDownloads = function() called.retry = true end,
            _showShelfSyncIssues = function() called.issues = true end,
        })
        local function buttons()
            local found = {}
            for _, row in ipairs(p:showSyncCenter().buttons) do
                for _, button in ipairs(row) do
                    assert.is_nil(found[button.text])
                    found[button.text] = button.callback
                end
            end
            return found
        end
        local standard = buttons()
        assert.is_nil(standard["Retry Failed Downloads"])
        assert.is_nil(standard["View Issues"])
        assert.is_nil(standard["Sync Shelves"])
        assert.is_nil(standard["Settings"])
        assert.is_nil(standard["Continue Reading"])
        assert.same({}, called)
        standard["Sync Pending"]()
        standard["Sync All"]()
        assert.is_true(called.queue)
        buttons()["Test Connection"]()
        buttons()["Preview Changes"]()
        buttons()["My Shelves (1)"]()
        p.failedDownloadCount = function() return 1 end
        p:rememberShelfResult({errors = {"bad file"}})
        buttons()["Retry Failed Downloads"]()
        buttons()["View Issues"]()
        assert.same({queue=true, diagnostics=true, preview=true, shelves=true, retry=true, issues=true}, called)
        p.shelf_sync_enabled = false
        assert.is_nil(buttons()["Sync All"])
        assert.is_nil(buttons()["Preview Changes"])
        p.password = ""
        assert.is_not_nil(buttons()["Connect to GrimmLink"])
        assert.is_nil(buttons()["Sync Pending"])
    end)

    it("keeps a paired reader out of raw KOSync credentials and refreshes the tab on disconnect", function()
        local p = newPlugin({ password = "" })
        p.reader_grant = {url=p.server_url, account=p.username, token="glr_test"}
        local function settings() return findMenuItem(p:buildTabItems(), "Settings").sub_item_table end
        local connection = findMenuItem(settings(), "Connection").sub_item_table
        assert.is_nil(findMenuItem(connection, "Advanced KOSync Settings"))
        local change = findMenuItem(connection, "Change or Revoke Device").sub_item_table
        assert.is_not_nil(findMenuItem(change, "Revoke Device"))
        assert.is_not_nil(findMenuItem(findMenuItem(settings(), "Shelf Sync").sub_item_table, "Book Updates"))
        p.reader_grant = false
        assert.is_not_nil(findMenuItem(findMenuItem(settings(), "Connection").sub_item_table, "KOSync Login"))
        assert.is_nil(findMenuItem(findMenuItem(settings(), "Shelf Sync").sub_item_table, "Book Updates"))
    end)

    it("distinguishes local work, the last upload receipt and live Adapter conflicts", function()
        local p = newPlugin({password = ""})
        p.reader_grant = {url=p.server_url, account=p.username, token="glr_test"}
        p.api.reader_route = {key="current"}
        p.api.route_result = {source="local", ms=230, status={
            upstream={state="online"}, uploads={pending=0, conflict=3, failed=1},
        }}
        p:rememberQueueResult({adapter_queued=2})
        local title = p:showSyncCenter().title
        assert.matches("Pending: 0 positions", title)
        assert.matches("2 sent to Adapter", title)
        assert.matches("Adapter conflicts: 3", title)
        assert.matches("Failed: 1", title)
        assert.is_nil(title:match("2 synced"))
        p.api.route_result = nil
        assert.is_nil(p:showSyncCenter().title:match("Adapter conflicts"))
    end)

    it("does not display an unsaved switch state when persistence fails", function()
        local p = newPlugin()
        local settings = findMenuItem(p:buildTabItems(), "Settings").sub_item_table
        local tracking = findMenuItem(settings, "Progress & Tracking").sub_item_table
        local pull = findMenuItem(tracking, "Check Progress on Open")
        pull.callback()
        assert.is_false(pull.checked_func())
        assert.is_false(p.db.settings.auto_pull_on_open)
        p.db.savePluginSetting = function() return false end
        pull.callback()
        assert.is_false(pull.checked_func())
        assert.are.equal("Could not save setting.", UIManager:getLastShown().text)
    end)

    it("reports busy shelf actions instead of silently ignoring taps during uploads", function()
        local p = newPlugin({_pending_job={}})
        local messages = {}
        p.showMessage = function(_, text) messages[#messages+1] = text end
        p:syncCollection(false, {})
        p:syncCollection(true, {})
        p:showMyShelves()
        assert.same({"Sync already in progress", "Sync already in progress"}, messages)
    end)
    it("saves an exact 1-10 rating into doc settings and queues metadata for the current book", function()
        local plugin = newPlugin()
        plugin.ui.doc_settings = newDocSettings({
            summary = { rating = 2 },
        })
        local messages = {}
        plugin.showMessage = function(_, text)
            messages[#messages + 1] = text
        end
        plugin.extractAndQueueCurrentMetadata = function(_, reason, context)
            assert.are.equal("reading-completion-rating", reason)
            assert.are.equal("/books/demo.epub", context.file_path)
            return {
                queued = { queued = 1, failed = 0 },
            }
        end

        local ok = plugin:setCurrentBookRating(7)

        assert.is_true(ok)
        assert.are.equal(4, plugin.ui.doc_settings._store.summary.rating)
        assert.are.same({
            value = 7,
            scale = 10,
            summary_rating = 4,
        }, plugin.ui.doc_settings._store.grimmlink_rating_state)
        assert.is_true(plugin.ui.doc_settings.flushed == true)
        assert.is_true(messages[1]:find("Rating saved", 1, true) ~= nil)
        assert.is_true(messages[1]:find("7/10", 1, true) ~= nil)
    end)

    it("builds a 10-scale metadata payload for exact Reading Completion ratings", function()
        local plugin = newPlugin()
        local payload = plugin:buildMetadataRatingPayload({
            dedupe_key = "hash-1:rating:7",
        }, {
            rating = 7,
            ratingScale = 10,
            datetime = "2026-06-02T10:00:00Z",
        })

        assert.are.same({
            dedupeKey = "hash-1:rating:7",
            value = 7,
            scale = 10,
            source = "koreader",
            updatedAt = "2026-06-02T10:00:00Z",
        }, payload)
    end)

    it("changes the rating dedupe key when the exact 1-10 score changes", function()
        local plugin = newPlugin()
        local dedupe_a = plugin:buildMetadataDedupeKey("hash-1", "rating", {
            rating = 7,
            ratingScale = 10,
        })
        local dedupe_b = plugin:buildMetadataDedupeKey("hash-1", "rating", {
            rating = 8,
            ratingScale = 10,
        })

        assert.are.equal("hash-1:rating:7", dedupe_a)
        assert.are.equal("hash-1:rating:8", dedupe_b)
        assert.are_not.equal(dedupe_a, dedupe_b)
    end)

    it("shows Reading Completion menu with finish, mark as read, rating, and cancel actions", function()
        local plugin = newPlugin()
        plugin.current_session = {
            file_path = "/books/demo.epub",
            book_id = 123,
        }
        plugin.buildManualReadStatusActions = function()
            return {
                { backend = "READ", label = "Mark as Read" },
                { backend = "READING", label = "Mark as Reading" },
            }
        end

        plugin:showReadingCompletionMenu()

        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.are.equal("Reading Completion", dialog.title)
        assert.are.equal("Finish & Sync Now", dialog.buttons[1][1].text)
        assert.are.equal("Mark as Read", dialog.buttons[2][1].text)
        assert.are.equal("Set Rating", dialog.buttons[3][1].text)
        assert.are.equal("Cancel", dialog.buttons[4][1].text)
        dialog.buttons[4][1].callback()
        assert.are.equal(dialog, UIManager.getLastClosed())
    end)

    it("dismisses status dialogs and routes a selected status to the book that opened them", function()
        local plugin = newPlugin({current_session = {file_path="/books/demo.epub", book_id=123}})
        plugin.refreshApiClient = function() return true end
        plugin.api.getSupportedReadStatuses = function() return true, {"READ", "PAUSED"} end
        local sent
        plugin.api.updateBookReadStatus = function(_, id, status)
            sent = {id, status}
            return true
        end
        plugin:showManualReadStatusMenu()
        local dialog = UIManager.getLastShown()
        dialog.buttons[#dialog.buttons][1].callback()
        assert.are.equal(dialog, UIManager.getLastClosed())
        assert.is_nil(sent)
        plugin:showManualReadStatusMenu()
        dialog = UIManager.getLastShown()
        dialog.buttons[2][1].callback()
        assert.are.equal(dialog, UIManager.getLastClosed())
        assert.same({123, "PAUSED"}, sent)
    end)

    it("sends only the open book through the existing progress workflow", function()
        local sent
        local p = newPlugin({current_session = {file_path="/books/demo.epub", file_hash="hash"}})
        p.syncThisBookFromPath = function(_, path) sent = path end
        local book = findMenuItem(p:buildTabItems(), "This Book")
        findMenuItem(book.sub_item_table, "Send Current Progress").callback()
        assert.are.equal("/books/demo.epub", sent)
    end)

    it("queues the live position once and preserves a paused conflict on manual send", function()
        local p = newPlugin({current_session = {file_path="/books/demo.epub", file_hash="hash", book_id=3}})
        local sent, reviews = 0, 0
        p.pushProgressSnapshot = function() error("no synchronous double send") end
        p.syncPendingNow = function(_, silent) assert.is_false(silent) sent=sent+1 end
        p.manualPullProgress = function() reviews=reviews+1 end
        p:syncThisBookFromPath(p.current_session.file_path)
        assert.are.equal(1, sent)
        local queued = p.db:getPendingProgress(100)
        assert.are.equal(1, #queued)
        assert.are.equal("hash", queued[1].file_hash)
        assert.are.equal("/4", json.decode(queued[1].payload_json).location)
        p.isProgressPaused = function() return true end
        p.queueProgressSnapshot = function() error("do not replace a paused payload") end
        p:syncThisBookFromPath(p.current_session.file_path)
        assert.are.equal(1, sent)
        assert.are.equal(1, reviews)
    end)

    it("shows Reading Completion from a close-book context even after the session is cleared", function()
        local plugin = newPlugin()
        plugin.current_session = nil
        plugin.buildManualReadStatusActions = function()
            return {
                { backend = "READ", label = "Mark as Read" },
            }
        end

        plugin:showReadingCompletionMenu({
            context = {
                file_path = "/books/demo.epub",
                file_hash = "hash-1",
                book_id = 123,
            },
        })

        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.are.equal("Reading Completion", dialog.title)
        assert.are.equal("Finish & Sync Now", dialog.buttons[1][1].text)
    end)

    it("prompts for Reading Completion once per completion cycle after closing a near-finished book", function()
        local plugin = newPlugin()
        plugin.ui.doc_settings = newDocSettings({})
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-1",
            book_id = 123,
            book_file_id = 456,
            start_time = os.time() - 60,
            start_snapshot = { percentage = 94.0, currentPage = 94 },
            book_type = "EPUB",
            tracking_enabled = true,
        }
        plugin.buildManualReadStatusActions = function()
            return {
                { backend = "READ", label = "Mark as Read" },
            }
        end
        plugin.validateSession = function()
            return true
        end
        plugin.getCurrentProgressSnapshot = function()
            return {
                file_path = "/books/demo.epub",
                bookHash = "hash-1",
                bookId = 123,
                bookFileId = 456,
                fileFormat = "EPUB",
                percentage = 99.2,
                currentPage = 99,
                totalPages = 100,
                progress = "/99",
                location = "/99",
                timestamp = os.time(),
            }
        end
        plugin.shouldPushProgress = function()
            return false
        end
        plugin.isOnline = function()
            return false
        end
        plugin.extractAndQueueCurrentMetadata = function()
            return { queued = { queued = 0, failed = 0 } }
        end

        plugin:endSession({ reason = "close" })

        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.are.equal("Reading Completion", dialog.title)
        assert.is_true(plugin.ui.doc_settings._store.grimmlink_reading_completion_prompt.prompted)

        UIManager:reset()
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-1",
            book_id = 123,
            book_file_id = 456,
            start_time = os.time() - 60,
            start_snapshot = { percentage = 98.0, currentPage = 98 },
            book_type = "EPUB",
            tracking_enabled = true,
        }

        plugin:endSession({ reason = "close" })

        assert.is_nil(UIManager.getLastShown())
    end)

    it("prompts for Reading Completion after KOReader end-of-book dialog is dismissed", function()
        local plugin = newPlugin()
        plugin.ui.doc_settings = newDocSettings({})
        plugin.current_session = {
            file_path = "/books/demo.epub",
            file_hash = "hash-1",
            book_id = 123,
            book_file_id = 456,
            start_time = os.time() - 60,
            start_snapshot = { percentage = 94.0, currentPage = 94 },
            book_type = "EPUB",
            tracking_enabled = true,
        }
        plugin.buildManualReadStatusActions = function()
            return {
                { backend = "READ", label = "Mark as Read" },
            }
        end
        local top_widget_checks = 0
        plugin.getCurrentProgressSnapshot = function()
            return {
                file_path = "/books/demo.epub",
                bookHash = "hash-1",
                bookId = 123,
                bookFileId = 456,
                fileFormat = "EPUB",
                percentage = 100,
                currentPage = 100,
                totalPages = 100,
                progress = "/100",
                location = "/100",
                timestamp = os.time(),
            }
        end
        local original_get_topmost = UIManager.getTopmostVisibleWidget
        UIManager.getTopmostVisibleWidget = function()
            top_widget_checks = top_widget_checks + 1
            if top_widget_checks == 1 then
                return { name = "end_document" }
            end
            return nil
        end

        plugin:onEndOfBook()

        UIManager.getTopmostVisibleWidget = original_get_topmost

        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.are.equal("Reading Completion", dialog.title)
        assert.is_true(plugin.ui.doc_settings._store.grimmlink_reading_completion_prompt.prompted)
        assert.is_true(top_widget_checks >= 2)
    end)

    it("waits for KOReader end-of-book dialog to disappear before showing Reading Completion", function()
        local plugin = newPlugin()
        local original_get_topmost = UIManager.getTopmostVisibleWidget
        local seen = 0
        UIManager.getTopmostVisibleWidget = function()
            seen = seen + 1
            if seen <= 3 then
                return { name = "end_document" }
            end
            return nil
        end
        local called = 0

        plugin:waitForKoreaderEndOfBookUi(function()
            called = called + 1
        end, 0)

        UIManager.getTopmostVisibleWidget = original_get_topmost

        assert.are.equal(1, called)
        assert.are.equal(4, seen)
    end)

    it("resets the completion prompt state after progress drops below the reread threshold", function()
        local plugin = newPlugin()
        plugin.ui.doc_settings = newDocSettings({
            grimmlink_reading_completion_prompt = {
                prompted = true,
                progress_percentage = 99.2,
            },
        })

        local should_prompt = plugin:shouldShowReadingCompletionPrompt({
            file_path = "/books/demo.epub",
            file_hash = "hash-1",
            book_id = 123,
        }, 80)

        assert.is_false(should_prompt)
        assert.is_false(plugin.ui.doc_settings._store.grimmlink_reading_completion_prompt.prompted)
    end)

    it("registers long-press file actions via FileManager file dialog buttons API", function()
        local rows = {}
        local plugin = newPlugin({
            ui = {
                file_dialog = { id = "dialog" },
                addFileDialogButtons = function(_, row_id, row_func)
                    rows[row_id] = row_func
                end,
            },
        })
        local calls = {}
        plugin.syncThisBookFromPath = function(_, file_path)
            calls[#calls + 1] = { name = "sync", file_path = file_path }
        end
        plugin.toggleTrackingByPath = function(_, file_path)
            calls[#calls + 1] = { name = "toggle", file_path = file_path }
        end
        plugin.matchBookByPath = function(_, file_path)
            calls[#calls + 1] = { name = "match", file_path = file_path }
        end
        plugin.showBookDebugInfoByPath = function(_, file_path)
            calls[#calls + 1] = { name = "debug", file_path = file_path }
        end

        assert.is_true(plugin:registerFileManagerHoldActions())
        assert.is_nil(rows.grimmlink_file_dialog_separator)
        assert.is_nil(rows.grimmlink_file_dialog_secondary)
        assert.is_not_nil(rows.grimmlink_file_dialog_primary("/books/demo.epub", true))
        for i, file in ipairs({ { file = "/books/demo.epub" },
                { filepath = "/books/demo.epub" }, { selected_path = "/books/demo.epub" } }) do
            local closed = 0
            local row = rows.grimmlink_file_dialog_primary(file, true, nil, function() closed = closed + 1 end)
            assert.are.equal(1, #row)
            row[1].callback()
            assert.are.equal(1, closed)
            local dialog = UIManager:getLastShown()
            assert.are.equal("Toggle Tracking", dialog.buttons[1][1].text)
            assert.are.equal("demo.epub", dialog.title)
            assert.are.equal(4, #dialog.buttons)
            dialog.buttons[i][1].callback()
        end
        assert.is_nil(rows.grimmlink_file_dialog_primary({}, true))
        assert.are.equal(3, #calls)
        assert.are.equal("toggle", calls[1].name)
        assert.are.equal("match", calls[2].name)
        assert.are.equal("debug", calls[3].name)
        for _, call in ipairs(calls) do
            assert.are.equal("/books/demo.epub", call.file_path)
        end

        assert.is_nil(rows.grimmlink_file_dialog_primary("/books", false, nil))
    end)

    it("does not reuse legacy shelf-books cache key across explicit shelf types", function()
        local plugin = newPlugin()
        plugin._shelf_books_cache = {
            ["2"] = {
                ts = os.time(),
                books = {
                    { bookId = 999 },
                },
            },
        }

        local magic_books = plugin:getCachedShelfBooks(2, "magic", 120)
        assert.is_nil(magic_books)

        local legacy_books = plugin:getCachedShelfBooks(2, nil, 120)
        assert.is_not_nil(legacy_books)
        assert.are.equal(1, #legacy_books)
        assert.are.equal(999, legacy_books[1].bookId)
    end)

    it("uses configured shelf_plan_batch_size when preparing shelf sync plan", function()
        local captured_plan_batch_size = nil
        local captured_selected_shelf_ids = nil
        local plugin = newPlugin({
            shelf_sync_enabled = true,
            sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 7,
            selected_regular_shelf_name = "Regular Shelf",
            sync_magic_shelf_enabled = false,
            shelf_plan_batch_size = 123,
            requireReady = function() return true end,
            refreshApiClient = function() return true end,
            isOnline = function() return true end,
            readShelfSnapshotToken = function() return nil end,
        })
        plugin.shelf_sync = {
            prepareSyncPlan = function(_, opts)
                captured_plan_batch_size = opts.plan_batch_size
                captured_selected_shelf_ids = opts.selected_shelf_ids_by_type
                return {
                    result = {
                        synced = 0,
                        skipped = 0,
                        failed = 0,
                        deleted = 0,
                        errors = {},
                        snapshot_unchanged = true,
                        snapshot_token = "token",
                    },
                    download_queue = {},
                    cleanup = {
                        remote_delete_sync = false,
                        downloaded_files_to_refresh = {},
                        downloaded_files_to_refresh_set = {},
                    },
                }
            end,
        }

        plugin:syncShelfNow(true)
        assert.are.equal(123, captured_plan_batch_size)
        assert.is_true(captured_selected_shelf_ids.regular["7"])
    end)

    it("uses live release checks for manual update checks", function()
        local plugin = newPlugin()
        local captured_use_cache = nil
        plugin.updater = {
            setAllowPrerelease = function() end,
            checkForUpdates = function(_, use_cache)
                captured_use_cache = use_cache
                return {
                    available = false,
                    current_version = "v1.0.1",
                    latest_version = "v1.0.1",
                }, nil
            end,
        }

        local result, err = plugin:checkForUpdates(false)
        assert.is_nil(err)
        assert.is_not_nil(result)
        assert.is_false(captured_use_cache)
    end)

    it("asks before installing on startup when auto update and startup checks are enabled", function()
        local plugin = newPlugin({
            auto_update_enabled = true,
            check_update_on_startup = true,
        })
        local seen_use_cache = nil
        local install_calls = 0
        plugin.updater = {
            setAllowPrerelease = function() end,
            checkForUpdates = function(_, use_cache)
                seen_use_cache = use_cache
                return {
                    available = true,
                    current_version = "v1.0.1",
                    latest_version = "v1.0.2",
                    release_info = {
                        download_url = "https://example.invalid/grimmlink.koplugin.zip",
                    },
                }, nil
            end,
            installUpdate = function(_, release_info)
                install_calls = install_calls + 1
                return release_info ~= nil, release_info and nil or "missing release"
            end,
        }

        plugin:maybeCheckForUpdatesOnStartup()
        assert.is_false(seen_use_cache)
        assert.are.equal(0, install_calls)

        local dialog = UIManager.getLastShown()
        assert.is_not_nil(dialog)
        assert.is_true(type(dialog.ok_callback) == "function")

        dialog.ok_callback()
        assert.are.equal(1, install_calls)
    end)

    it("skips metadata index/cache writes for unchanged snapshot with no downloads", function()
        local write_index_called = 0
        local upsert_cache_called = 0
        local plugin = newPlugin({
            shelf_sync_enabled = true,
            sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 1,
            selected_regular_shelf_name = "Regular Shelf",
            sync_magic_shelf_enabled = false,
            two_way_shelf_delete_sync = false,
            shelf_fast_sync_enabled = false,
            download_dir = "/storage/emulated/0/koreader/books/Book",
            refreshApiClient = function() return true end,
            requireReady = function() return true end,
        })
        plugin.shelf_sync = {
            prepareSyncPlan = function()
                return {
                    result = {
                        synced = 0,
                        skipped = 5,
                        failed = 0,
                        deleted = 0,
                        errors = {},
                        snapshot_token = "snapshot-token",
                        snapshot_unchanged = true,
                    },
                    download_queue = {},
                    cleanup = {
                        shelf_id = 1,
                        shelf_type = "regular",
                        download_dir = "/storage/emulated/0/koreader/books/Book",
                        delete_sdr = false,
                        remote_delete_sync = false,
                        sync_start = os.time(),
                        downloaded_files_to_refresh = {},
                        downloaded_files_to_refresh_set = {},
                    },
                }
            end,
            resolveDownloadDir = function(_, dir) return dir end,
            writeMetadataIndex = function()
                write_index_called = write_index_called + 1
                return "/tmp/index.json"
            end,
            upsertBookInfoCache = function()
                upsert_cache_called = upsert_cache_called + 1
                return { inserted = 0, updated = 0, skipped = 0 }
            end,
        }

        local result = plugin:syncShelfNow(true)
        assert.is_nil(result)
        assert.are.equal(0, write_index_called)
        assert.are.equal(0, upsert_cache_called)
    end)

    it("falls back to blocking downloads when async start becomes unavailable", function()
        local execute_download_calls = 0
        local write_index_called = 0
        local upsert_cache_called = 0
        local completion_result = nil
        local plugin = newPlugin({
            getAvailableDiskBytes = function() return 1024 * 1024 * 1024 end,
            shelf_sync_enabled = true,
            sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 1,
            selected_regular_shelf_name = "Regular Shelf",
            sync_magic_shelf_enabled = false,
            two_way_shelf_delete_sync = false,
            shelf_fast_sync_enabled = false,
            refresh_bookinfo_after_shelf_sync = false,
            download_dir = "/storage/emulated/0/koreader/books/Book",
            refreshApiClient = function() return true end,
            requireReady = function() return true end,
            isOnline = function() return true end,
        })
        plugin.api.isAsyncDownloadAvailable = function()
            return true
        end
        plugin.api.cancelAsyncDownload = function() end
        plugin.shelf_sync = {
            prepareSyncPlan = function()
                return {
                    result = {
                        synced = 0,
                        skipped = 0,
                        failed = 0,
                        deleted = 0,
                        errors = {},
                        snapshot_token = "snapshot-token",
                    },
                    download_queue = {
                        {
                            book_id = 11,
                            title = "Fallback Book",
                            book = {
                                fileSizeKb = 128,
                            },
                        },
                    },
                    cleanup = {
                        shelf_id = 1,
                        shelf_type = "regular",
                        download_dir = "/storage/emulated/0/koreader/books/Book",
                        delete_sdr = false,
                        remote_delete_sync = false,
                        sync_start = os.time(),
                        downloaded_files_to_refresh = {},
                        downloaded_files_to_refresh_set = {},
                    },
                }
            end,
            startAsyncDownload = function()
                return nil, "tool missing"
            end,
            executeDownload = function()
                execute_download_calls = execute_download_calls + 1
                return true
            end,
            resolveDownloadDir = function(_, dir) return dir end,
            writeMetadataIndex = function()
                write_index_called = write_index_called + 1
                return "/tmp/index.json"
            end,
            upsertBookInfoCache = function()
                upsert_cache_called = upsert_cache_called + 1
                return { inserted = 0, updated = 0, skipped = 0 }
            end,
        }

        local result = plugin:syncShelfNow(true, {
            on_complete = function(sync_result)
                completion_result = sync_result
            end,
        })

        assert.is_nil(result)
        assert.are.equal(1, execute_download_calls)
        assert.are.equal(1, write_index_called)
        assert.are.equal(1, upsert_cache_called)
        assert.is_not_nil(completion_result)
        assert.are.equal(1, completion_result.synced)
        assert.are.equal(0, completion_result.failed)
        assert.are.same({
            used = true,
            reason = "async_start_failed bookId=11: tool missing",
        }, completion_result.async_fallback)
        assert.is_false(plugin._shelf_sync_running)
        assert.are.equal(false, plugin.api._async_available)
    end)

    it("does not plan downloads or cleanup until a complete background shelf response arrives", function()
        local plugin = newPlugin({ canRunAdapterTask = Grimmlink.canRunAdapterTask,
            shelf_sync_enabled = true, sync_regular_shelf_enabled = true, selected_regular_shelf_id = 3,
            two_way_shelf_delete_sync = true })
        local scheduled, result
        local fetched = false
        plugin.runAfterUiSettles = function(_, work) scheduled = work end
        plugin.api.getShelfBooks = function(_, id, shelf_type)
            assert.are.equal(3, id)
            assert.are.equal("regular", shelf_type)
            fetched = true
            return false, "upstream timeout", 504
        end
        plugin.shelf_sync = { prepareSyncPlan = function() error("must not plan from a failed fetch") end }
        plugin:syncShelfNow(true, { on_complete = function(value) result = value end })
        assert.is_true(plugin._shelf_sync_running)
        assert.is_false(fetched)
        assert.is_nil(result)
        scheduled()
        assert.is_true(fetched)
        assert.is_false(plugin._shelf_sync_running)
        assert.is_truthy(result.errors[1]:find("upstream timeout", 1, true))
    end)

    it("uses advertised features only on the same route and account", function()
        local plugin = newPlugin()
        plugin:rememberAdapterFeatures({magicShelfSync=false, shelfSnapshotV1=true})
        assert.is_false(plugin:adapterFeatures().magicShelfSync)
        plugin.username = "other"
        assert.is_nil(plugin:adapterFeatures())
        plugin.username = "reader"
        plugin.active_url = "https://another.example"
        assert.is_nil(plugin:adapterFeatures())
    end)

    it("does a fresh retry without a cached plan, removal drain or full-shelf cleanup", function()
        local plugin = newPlugin({
            shelf_sync_enabled=true, sync_regular_shelf_enabled=true, selected_regular_shelf_id=3,
            sync_magic_shelf_enabled=true, selected_magic_shelf_id=4, two_way_shelf_delete_sync=true,
            checkDiskSpaceForShelfItem=function() return true end,
            refreshApiClient=function() return true end, requireReady=function() return true end,
            _showSyncProgress=function() end, _closeSyncProgress=function() end, showShelfSyncMessage=function() end,
            _updateSyncProgressPct=function() end, _broadcastSyncResult=function() end,
        })
        local loads, downloads, plans, probes = 0, 0, 0, 0
        plugin.api.getCapabilities = function()
            probes=probes+1
            return {shelfSnapshotV1=true, magicShelfSync=false}
        end
        plugin.api.getShelfBooks = function(_,id,kind,snapshot)
            assert.is_true(snapshot)
            assert.are.equal("regular",kind)
            loads=loads+1
            return true, {{bookId=2,bookFileId=loads}}, 200
        end
        plugin.api.isAsyncDownloadAvailable=function() return false end
        plugin.shelf_sync = {
            prepareSyncPlan=function(_, opts)
                plans=plans+1
                if plans==2 then
                    assert.is_true(opts.retry_ids["2"])
                    assert.is_false(opts.remote_delete_sync)
                end
                return {result={synced=0,failed=0,skipped=0,deleted=0,errors={}},
                    download_queue={{book_id=2,book=opts.preloaded_remote_books[1],title="Retry"}},
                    cleanup={shelf_id=3,sync_start=1,remote_delete_sync=false}}
            end,
            resolveDownloadDir=function() return "/books" end,
            executeDownload=function(_,item)
                downloads=downloads+1
                assert.are.equal(downloads,item.book.bookFileId)
                return downloads==2,"timeout"
            end,
        }
        plugin:syncShelfNow(false)
        plugin.shelf_fast_sync_enabled=true
        plugin.getCachedShelfBooks=function() error("retry should bypass cached books") end
        plugin:retryFailedDownloads()
        plugin:retryFailedDownloads()
        assert.are.same({2,2,2,1},{loads,downloads,plans,probes})
    end)

    it("keeps every failed book and shows actionable HTTP 502 details", function()
        local plugin = newPlugin()
        local result = { synced = 1, skipped = 0, failed = 2, deleted = 0, errors = {} }
        plugin:_recordShelfBookIssue(result, { book_id = 11, title = "First book" }, "Download failed: HTTP 502")
        plugin:_recordShelfBookIssue(result, { book_id = 12, title = "Second book" }, "network timeout")
        plugin:_showSyncCompletionSummary(result)

        local summary = UIManager:getLastShown()
        assert.is_nil(summary.timeout)
        assert.is_truthy(summary.title:find("Failed", 1, true))
        summary.buttons[1][1].callback()
        local issues = UIManager:getLastShown()
        assert.is_truthy(issues.buttons[1][1].text:find("First book", 1, true))
        assert.is_truthy(issues.buttons[2][1].text:find("Second book", 1, true))
        issues.buttons[1][1].callback()
        local detail = UIManager:getLastShown().text
        assert.is_truthy(detail:find("First book", 1, true))
        assert.is_truthy(detail:find("502", 1, true))
        assert.is_truthy(detail:find("Grimmory", 1, true))
        assert.is_nil(detail:find("deleted", 1, true))
    end)

    it("paginates book problems and preserves other sync errors", function()
        local plugin = newPlugin()
        local result = { synced = 0, skipped = 0, failed = 7, deleted = 0, errors = {} }
        for i = 1, 7 do
            plugin:_recordShelfBookIssue(result, { book_id = i, title = "Book " .. i }, "connection timeout")
        end
        result.errors[#result.errors + 1] = "Shelf cleanup failed"
        plugin:_showSyncCompletionSummary(result)
        UIManager:getLastShown().buttons[1][1].callback()
        local first = UIManager:getLastShown()
        assert.is_truthy(first.buttons[1][1].text:find("Book 1", 1, true))
        first.buttons[#first.buttons][2].callback() -- next page
        local next_page = UIManager:getLastShown()
        assert.is_truthy(next_page.buttons[1][1].text:find("Book 6", 1, true))
        next_page.buttons[3][1].callback() -- other sync error
        assert.is_truthy(UIManager:getLastShown().text:find("Shelf cleanup failed", 1, true))
    end)

    it("reports only known failure causes and keeps successful summaries simple", function()
        local plugin = newPlugin()
        assert.is_truthy(plugin:_shelfIssueExplanation("HTTP 401"):find("Authentication", 1, true))
        assert.is_truthy(plugin:_shelfIssueExplanation("HTTP 404"):find("not found", 1, true))
        assert.is_truthy(plugin:_shelfIssueExplanation("HTTP 504"):find("504", 1, true))
        assert.is_truthy(plugin:_shelfIssueExplanation("network timeout"):find("timed out", 1, true))
        assert.is_truthy(plugin:_shelfIssueExplanation("Invalid filename for bookId=12"):find("filename", 1, true))
        assert.is_truthy(plugin:_shelfIssueExplanation("Failed to delete local bookId=12"):find("removed", 1, true))
        local generic = plugin:_shelfIssueExplanation("Download HTTP error; the status code is unavailable.")
        assert.is_truthy(generic:find("status code was not available", 1, true))
        assert.is_nil(generic:find("502", 1, true))
        plugin:_showSyncCompletionSummary({ synced = 1, skipped = 0, failed = 0, deleted = 0, errors = {} })
        assert.is_truthy(UIManager:getLastShown().text:find("Shelf Sync Complete", 1, true))
        assert.are.equal(8, UIManager:getLastShown().timeout)
    end)

    for _, transport in ipairs({ "blocking", "native", "shell" }) do
        local transport_name = transport
        it("records book title and failure from " .. transport_name .. " shelf downloads", function()
            local plugin = newPlugin({
                shelf_sync_enabled = true, sync_regular_shelf_enabled = true,
                selected_regular_shelf_id = 3, two_way_shelf_delete_sync = false,
                checkDiskSpaceForShelfItem = function() return true end,
                refreshApiClient = function() return true end,
                requireReady = function() return true end,
                canRunAdapterTask = function() return transport_name == "native" end,
            })
            local result
            local item = { book_id = 11, title = "A failed book", dest_path = "./failed.epub", book = {} }
            plugin.api.isAsyncDownloadAvailable = function() return transport_name == "shell" end
            plugin.api.pollAsyncDownload = function() return "failed", 0, 0, 22 end
            plugin.runAdapterRequest = function(_, _, callback) callback(false, "Download failed: HTTP 502") end
            plugin.shelf_sync = {
                prepareSyncPlan = function()
                    return { result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {} },
                        download_queue = { item }, cleanup = { shelf_id = 3, sync_start = os.time() } }
                end,
                executeDownload = function() return false, "Download failed: HTTP 502" end,
                startAsyncDownload = function() return {} end,
                resolveDownloadDir = function(_, dir) return dir end,
            }
            plugin:syncShelfNow(true, { _fetched_books = {}, on_complete = function(value) result = value end })
            assert.are.equal(1, result.failed)
            assert.are.equal("A failed book", result.book_issues[1].title)
            if transport_name == "shell" then
                assert.is_nil(result.book_issues[1].reason:find("502", 1, true))
                assert.is_truthy(result.book_issues[1].reason:find("status code is unavailable", 1, true))
            else
                assert.is_truthy(result.book_issues[1].reason:find("502", 1, true))
            end
        end)
    end

    it("shows both failed downloads from a real shelf run in the issue dialog", function()
        local plugin = newPlugin({
            shelf_sync_enabled = true, sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 3, two_way_shelf_delete_sync = false,
            checkDiskSpaceForShelfItem = function() return true end,
            refreshApiClient = function() return true end,
            requireReady = function() return true end,
            _showSyncProgress = function() end, _updateSyncProgressPct = function() end,
            _closeSyncProgress = function() end, showShelfSyncMessage = function() end,
            _broadcastSyncResult = function() end,
        })
        plugin.api.isAsyncDownloadAvailable = function() return false end
        plugin.shelf_sync = {
            prepareSyncPlan = function()
                return { result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {} },
                    download_queue = {
                        { book_id = 1, title = "First broken book", book = {} },
                        { book_id = 2, title = "Second broken book", book = {} },
                    }, cleanup = { shelf_id = 3, sync_start = os.time() } }
            end,
            executeDownload = function(_, item)
                return false, item.book_id == 1 and "Download failed: HTTP 502" or "network timeout"
            end,
            resolveDownloadDir = function(_, dir) return dir end,
        }
        plugin:syncShelfNow(false, { _fetched_books = {} })
        local summary = UIManager:getLastShown()
        assert.is_truthy(summary.title:find("Failed", 1, true))
        assert.are.equal("Retry Failed Downloads", summary.buttons[2][1].text)
        local retry
        plugin.syncShelfNow = function(_, _, opts) retry=opts end
        plugin.username = "someone-else"
        plugin:retryFailedDownloads()
        assert.is_nil(retry)
        plugin.username = "reader"
        summary.buttons[2][1].callback()
        assert.are.same({["1"]=true, ["2"]=true}, retry.retry_ids)
        assert.are.equal(3,retry.selection_override.id)
        summary.buttons[1][1].callback()
        local issues = UIManager:getLastShown()
        assert.are.equal("First broken book", issues.buttons[1][1].text)
        assert.are.equal("Second broken book", issues.buttons[2][1].text)
    end)

    it("includes issues from both shelves in the final summary", function()
        local plugin = newPlugin({
            shelf_sync_enabled = true, sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 3, sync_magic_shelf_enabled = true,
            selected_magic_shelf_id = 4, two_way_shelf_delete_sync = false,
            checkDiskSpaceForShelfItem = function() return true end,
            refreshApiClient = function() return true end, requireReady = function() return true end,
            _showSyncProgress = function() end, _updateSyncProgressPct = function() end,
            _closeSyncProgress = function() end, showShelfSyncMessage = function() end,
            _broadcastSyncResult = function() end,
        })
        plugin.api.isAsyncDownloadAvailable = function() return false end
        plugin.shelf_sync = {
            prepareSyncPlan = function(_, opts)
                local title = opts.shelf_type == "magic" and "Magic book" or "Regular book"
                return { result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {} },
                    download_queue = { { book_id = opts.shelf_id, title = title, book = {} } },
                    cleanup = { shelf_id = opts.shelf_id, sync_start = os.time() } }
            end,
            executeDownload = function() return false, "Download failed: HTTP 502" end,
            resolveDownloadDir = function(_, dir) return dir end,
        }
        plugin:syncShelfNow(false, { _fetched_books = {} })
        UIManager:getLastShown().buttons[1][1].callback()
        local issues = UIManager:getLastShown()
        assert.are.equal("Regular book", issues.buttons[1][1].text)
        assert.are.equal("Magic book", issues.buttons[2][1].text)
    end)

    it("keeps earlier shelf issues if the follow-up shelf cannot be planned", function()
        local plugin = newPlugin({
            shelf_sync_enabled = true, sync_regular_shelf_enabled = true,
            selected_regular_shelf_id = 3, sync_magic_shelf_enabled = true,
            selected_magic_shelf_id = 4, two_way_shelf_delete_sync = false,
            checkDiskSpaceForShelfItem = function() return true end,
            refreshApiClient = function() return true end, requireReady = function() return true end,
            _showSyncProgress = function() end, _updateSyncProgressPct = function() end,
            _closeSyncProgress = function() end, showShelfSyncMessage = function() end,
            _broadcastSyncResult = function() end, logErr = function() end,
        })
        plugin.api.isAsyncDownloadAvailable = function() return false end
        plugin.shelf_sync = {
            prepareSyncPlan = function(_, opts)
                if opts.shelf_type == "magic" then error("planning broke") end
                return { result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {} },
                    download_queue = { { book_id = 3, title = "Regular book", book = {} } },
                    cleanup = { shelf_id = 3, sync_start = os.time() } }
            end,
            executeDownload = function() return false, "Download failed: HTTP 502" end,
            resolveDownloadDir = function(_, dir) return dir end,
        }
        plugin:syncShelfNow(false, { _fetched_books = {} })
        UIManager:getLastShown().buttons[1][1].callback()
        local issues = UIManager:getLastShown()
        assert.are.equal("Regular book", issues.buttons[1][1].text)
        issues.buttons[2][1].callback()
        assert.is_truthy(UIManager:getLastShown().text:find("planning broke", 1, true))
    end)

    it("keeps Thai titles intact and distinguishes download speed from verification", function()
        local plugin = newPlugin()
        local title = string.rep("ก", 40)
        local original = UIManager.forceRePaint
        UIManager.forceRePaint = function() end
        plugin:_showSyncProgress(1, 2, title .. "ข", {bytes=1048576, total=2097152, pct=50, rate=524288})
        local downloading = UIManager:getLastShown().text
        plugin:_showSyncProgress(1, 2, title, {bytes=2097152, total=2097152, pct=100, verifying=true})
        local verifying = UIManager:getLastShown().text
        UIManager.forceRePaint = original
        assert.is_truthy(downloading:find(title .. "…", 1, true))
        assert.is_truthy(downloading:find("0.50 MiB/s", 1, true))
        assert.is_truthy(verifying:find("Verifying SHA-256", 1, true))
        assert.is_nil(verifying:find("MiB/s", 1, true))
    end)

    it("downloads without shell tools and records the book only after publishing it", function()
        local path = "./test-native-shelf-download.epub"
        local stage = path .. ".grimmlink-download"
        local plugin = newPlugin({ canRunAdapterTask = Grimmlink.canRunAdapterTask,
            shelf_sync_enabled = true, sync_regular_shelf_enabled = true, selected_regular_shelf_id = 3,
            two_way_shelf_delete_sync = false, checkDiskSpaceForShelfItem = function() return true end })
        local item = { book_id = 11, title = "Test book", dest_path = path, book = {} }
        local recorded = false
        local result
        plugin.api.getShelfBooks = function() return true, { { bookId = 11 } }, 200 end
        plugin.shelf_sync = {
            resolveDownloadDir = function(_, dir) return dir end,
            prepareSyncPlan = function(_, opts)
                assert.are.equal(11, opts.preloaded_remote_books[1].bookId)
                return {
                    result = { synced = 0, skipped = 0, failed = 0, deleted = 0, errors = {} },
                    download_queue = { item },
                    cleanup = { shelf_id = 3, sync_start = os.time() },
                }
            end,
            downloadItemToFile = function(_, book, opts, api, staged_path)
                assert.are.equal(item, book)
                assert.are.equal(30, opts.request_timeout)
                assert.are_not.equal(plugin.api, api)
                assert.are.equal(stage, staged_path)
                assert.is_nil(io.open(path, "rb"))
                local file = assert(io.open(staged_path, "wb"))
                file:write("test content")
                file:close()
                return true
            end,
            recordDownload = function(_, book)
                local file = assert(io.open(book.dest_path, "rb"))
                local content = file:read("*a")
                file:close()
                assert.are.equal("test content", content)
                recorded = true
            end,
        }
        local ok, err = pcall(plugin.syncShelfNow, plugin, true, { on_complete = function(value) result = value end })
        os.remove(path)
        os.remove(stage)
        assert.is_true(ok, err)
        assert.is_true(recorded)
        assert.are.equal(1, result.synced)
        assert.is_false(plugin._shelf_sync_running)
    end)
end)
