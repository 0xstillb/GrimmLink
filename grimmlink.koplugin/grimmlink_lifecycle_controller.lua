local M = {}

-- SimpleUI lists files in its own icon picker independently of the dispatcher.
local icon_name = "GrimmLink_Shelf_Sync.svg"
function M.installShelfIcon(plugin_dir, storage, fs)
    if not (plugin_dir and storage and storage.getSettingsDir and fs) then return end
    local root = storage:getSettingsDir() .. "/simpleui"
    local dir = root .. "/sui_icons"
    local destination = dir .. "/" .. icon_name
    if fs.attributes(destination) then return end
    if fs.attributes(root, "mode") ~= "directory" then
        if not fs.attributes(plugin_dir .. "/../simpleui.koplugin/main.lua") or not fs.mkdir(root) then return end
    end
    if not fs.attributes(dir) and not fs.mkdir(dir) then return end
    local input = io.open(plugin_dir .. "/icons/" .. icon_name, "rb")
    if not input then return end
    local svg = input:read("*a")
    input:close()
    if not svg or #svg == 0 then return end
    local tmp = destination .. ".tmp"
    local output = io.open(tmp, "wb")
    if not output then return end
    local written = output:write(svg)
    local closed = output:close()
    if not written or not closed or fs.attributes(destination) or not os.rename(tmp, destination) then
        os.remove(tmp)
    end
end

function M.install(Grimmlink, deps)
    deps = deps or {}
    local APIClient = deps.APIClient
    local Database = deps.Database
    local Deletion = deps.Deletion
    local Dispatcher = deps.Dispatcher
    local FileLogger = deps.FileLogger
    local MenuActions = deps.MenuActions
    local Matching = deps.Matching
    local PendingSync = deps.PendingSync
    local ProgressSync = deps.ProgressSync
    local ShelfSync = deps.ShelfSync
    local UIManager = deps.UIManager
    local Updater = deps.Updater
    local Util = deps.Util
    local realpath = deps.realpath
    local DEFAULTS = deps.DEFAULTS
    local READING_COMPLETION_END_DIALOG_INITIAL_DELAY_SECONDS = deps.READING_COMPLETION_END_DIALOG_INITIAL_DELAY_SECONDS
    local detectPluginDir = deps.detectPluginDir
    local normalizeNickname = deps.normalizeNickname
    local normalizeShelfType = deps.normalizeShelfType
    local normalizeSsid = deps.normalizeSsid
    local normalizeUpdateChannel = deps.normalizeUpdateChannel
    local nowUtc = deps.nowUtc

function Grimmlink:registerDispatcherActions()
    if not Dispatcher or type(Dispatcher.registerAction) ~= "function" then
        return
    end
    pcall(function()
        Dispatcher:registerAction("GrimmLinkSyncPending", { title = "GrimmLink Sync Pending", category = "none", event = "GrimmLinkSyncPending", general = true })
        Dispatcher:registerAction("GrimmLinkTestConnection", { title = "GrimmLink Test Connection", category = "none", event = "GrimmLinkTestConnection", general = true })
        Dispatcher:registerAction("GrimmLinkSyncShelf", { title = "GrimmLink Sync Shelf", category = "none", event = "GrimmLinkSyncShelf", general = true })
        Dispatcher:registerAction("GrimmLinkSyncCenter", { title = "GrimmLink Sync Center", category = "none", event = "GrimmLinkSyncCenter", general = true })
        Dispatcher:registerAction("GrimmLinkContinueReading", { title = "GrimmLink Continue Reading", category = "none", event = "GrimmLinkContinueReading", general = true })
    end)
end

function Grimmlink:onGrimmLinkContinueReading()
    self:runAfterUiSettles(function() self:showContinueReading() end)
end

function Grimmlink:onGrimmLinkSyncCenter()
    self:runAfterUiSettles(function() self:showSyncCenter() end)
end

function Grimmlink:onGrimmLinkSyncPending()
    self:syncPendingNow(false)
end

function Grimmlink:onGrimmLinkTestConnection()
    self:testConnection()
end

function Grimmlink:onGrimmLinkSyncShelf()
    self:runAfterUiSettles(function()
        self:syncShelfNow(false)
    end)
end

function Grimmlink:init()
    self.plugin_dir = detectPluginDir()
    pcall(M.installShelfIcon, self.plugin_dir, deps.DataStorage, deps.lfs)

    -- Register menu as early as possible so Tools->GrimmLink can appear
    -- even if later module initialization fails.
    if not self:ensureMainMenuRegistered() then
        self:scheduleMenuRegistrationRetry()
    end

    self.db = Database and type(Database.new) == "function" and Database:new() or nil
    if self.db and type(self.db.init) == "function" then
        local ok, err = pcall(self.db.init, self.db)
        if not ok then
            self:logErr("GrimmLink database init error:", tostring(err))
        end
    else
        self:logErr("GrimmLink database module unavailable")
    end

    self.file_logger = FileLogger and FileLogger.new and FileLogger:new() or nil
    if self.file_logger and type(self.file_logger.init) == "function" then
        pcall(function()
            self.file_logger:init(self.plugin_dir)
        end)
    end

    self.api = APIClient and type(APIClient.new) == "function" and APIClient:new() or nil
    self.shelf_sync = ShelfSync and type(ShelfSync.new) == "function" and ShelfSync:new(self.db, self.api) or nil
    self.updater = Updater and type(Updater.new) == "function" and Updater:new() or nil
    self.util = Util or nil
    self.pending_sync = PendingSync and type(PendingSync.new) == "function" and PendingSync.new() or nil
    self.progress_sync = ProgressSync and type(ProgressSync.new) == "function" and ProgressSync.new() or nil
    self.deletion = Deletion and type(Deletion.new) == "function" and Deletion.new() or nil
    self.matching = Matching and type(Matching.new) == "function" and Matching.new() or nil
    self.menu_actions = MenuActions and type(MenuActions.new) == "function" and MenuActions.new() or nil

    self.enabled = self:readSetting("enabled", DEFAULTS.enabled)
    self.settings_tab_enabled = self:readSetting("settings_tab_enabled", DEFAULTS.settings_tab_enabled)
    self:installSettingsTab()
    self:registerFileManagerHoldActions()
    local legacy_auth_key = self.db and self.db:getPluginSetting("auth_key") or nil
    self.server_url = self:readSetting("server_url", DEFAULTS.server_url)
    self.remote_url = self:readSetting("remote_url", DEFAULTS.remote_url)
    self.local_url_nickname = normalizeNickname(self:readSetting("local_url_nickname", DEFAULTS.local_url_nickname))
    self.remote_url_nickname = normalizeNickname(self:readSetting("remote_url_nickname", DEFAULTS.remote_url_nickname))
    self.home_ssid = normalizeSsid(self:readSetting("home_ssid", DEFAULTS.home_ssid))
    self.reader_grant = self:readSetting("reader_grant",false)
    self.connection_mode = self:readSetting("connection_mode","auto")
    self.username = self:readSetting("username", DEFAULTS.username)
    self.password = self:readSetting("password", legacy_auth_key or DEFAULTS.password)
    self.first_run_setup_completed = self:readSetting("first_run_setup_completed", DEFAULTS.first_run_setup_completed)
    self.first_run_setup_dismissed = self:readSetting("first_run_setup_dismissed", DEFAULTS.first_run_setup_dismissed)
    self.device_name = self:readSetting("device_name", self:defaultDeviceName())
    self.device_id = self:readSetting("device_id", self:defaultDeviceId())
    self.auto_pull_on_open = self:readSetting("auto_pull_on_open", DEFAULTS.auto_pull_on_open)
    self.auto_push_on_close = self:readSetting("auto_push_on_close", DEFAULTS.auto_push_on_close)
    self.offline_queue_enabled = self:readSetting("offline_queue_enabled", DEFAULTS.offline_queue_enabled)
    self.e_reader_friendly_mode = self:readSetting("e_reader_friendly_mode", DEFAULTS.e_reader_friendly_mode)
    self.auto_sync_cooldown_seconds = DEFAULTS.auto_sync_cooldown_seconds
    self.ask_wifi_before_sync = self:readSetting("ask_wifi_before_sync", DEFAULTS.ask_wifi_before_sync)
    self.sync_on_network_connected = self:readSetting("sync_on_network_connected", DEFAULTS.sync_on_network_connected)
    self.network_sync_cooldown_seconds = self:readSetting("network_sync_cooldown_seconds", DEFAULTS.network_sync_cooldown_seconds)
    self.pending_shelf_removal_retry_cooldown_seconds = self:readSetting(
        "pending_shelf_removal_retry_cooldown_seconds",
        DEFAULTS.pending_shelf_removal_retry_cooldown_seconds
    )
    self.pending_shelf_removal_retry_cooldown_seconds = math.floor(
        tonumber(self.pending_shelf_removal_retry_cooldown_seconds)
            or DEFAULTS.pending_shelf_removal_retry_cooldown_seconds
    )
    if self.pending_shelf_removal_retry_cooldown_seconds < 0 then
        self.pending_shelf_removal_retry_cooldown_seconds = 0
    elseif self.pending_shelf_removal_retry_cooldown_seconds > 86400 then
        self.pending_shelf_removal_retry_cooldown_seconds = 86400
    end
    self.local_fail_cooldown_seconds = 60
    self.local_request_timeout_seconds = 2
    self.remote_request_timeout_seconds = 1
    self.resume_refresh_delay_seconds = 1.0
    self.resume_shelf_sync_delay_seconds = 4.0
    self.resume_network_grace_seconds = 12
    self._local_fail_cooldown_until = 0
    self.active_url = ""
    self.active_url_source = "unknown"
    self.last_url_switch_reason = ""
    self.last_url_switch_at = nil
    self.last_connection_error_category = nil
    self.last_connection_error_message_safe = nil
    self.last_connection_test_at = nil
    self.last_connection_test_result = nil
    self.debug_logging = self:readSetting("debug_logging", DEFAULTS.debug_logging)
    self.log_to_file = self:readSetting("log_to_file", DEFAULTS.log_to_file)
    self.threshold_percent = self:readSetting("threshold_percent", DEFAULTS.threshold_percent)
    self.send_reflowable_percentage = self:readSetting("send_reflowable_percentage", DEFAULTS.send_reflowable_percentage)
    if self.send_reflowable_percentage ~= true then
        self.send_reflowable_percentage = true
        if self.db then
            self.db:savePluginSetting("send_reflowable_percentage", true)
        end
    end
    self.threshold_minutes = self:readSetting("threshold_minutes", DEFAULTS.threshold_minutes)
    self.threshold_pages = self:readSetting("threshold_pages", DEFAULTS.threshold_pages)
    self.session_min_seconds = self:readSetting("session_min_seconds", DEFAULTS.session_min_seconds)
    self.shelf_sync_enabled = self:readSetting("shelf_sync_enabled", DEFAULTS.shelf_sync_enabled)
    self.shelf_id = self:readSetting("shelf_id", DEFAULTS.shelf_id)
    self.shelf_name = self:readSetting("shelf_name", DEFAULTS.shelf_name)
    self.shelf_type = normalizeShelfType(self:readSetting("shelf_type", DEFAULTS.shelf_type))
    self.download_dir = self:readSetting("download_dir", DEFAULTS.download_dir)
    self.sync_regular_shelf_enabled = self:readSetting("sync_regular_shelf_enabled", DEFAULTS.sync_regular_shelf_enabled)
    self.selected_regular_shelf_id = self:readSetting("selected_regular_shelf_id", DEFAULTS.selected_regular_shelf_id)
    self.selected_regular_shelf_name = self:readSetting("selected_regular_shelf_name", DEFAULTS.selected_regular_shelf_name)
    self.sync_magic_shelf_enabled = self:readSetting("sync_magic_shelf_enabled", DEFAULTS.sync_magic_shelf_enabled)
    self.selected_magic_shelf_id = self:readSetting("selected_magic_shelf_id", DEFAULTS.selected_magic_shelf_id)
    self.selected_magic_shelf_name = self:readSetting("selected_magic_shelf_name", DEFAULTS.selected_magic_shelf_name)
    self.use_separate_magic_download_dir = self:readSetting("use_separate_magic_download_dir", DEFAULTS.use_separate_magic_download_dir)
    self.magic_download_dir = self:readSetting("magic_download_dir", DEFAULTS.magic_download_dir)

    if self.shelf_id ~= nil and self.shelf_type ~= "magic" and self.selected_regular_shelf_id == nil then
        self.selected_regular_shelf_id = self.shelf_id
        self.selected_regular_shelf_name = self.shelf_name
        self.sync_regular_shelf_enabled = self.shelf_sync_enabled == true
        self:saveSetting("selected_regular_shelf_id", self.selected_regular_shelf_id)
        self:saveSetting("selected_regular_shelf_name", self.selected_regular_shelf_name)
        self:saveSetting("sync_regular_shelf_enabled", self.sync_regular_shelf_enabled)
    end

    self.shelf_fast_sync_enabled = self:readSetting("shelf_fast_sync_enabled", DEFAULTS.shelf_fast_sync_enabled)
    self.shelf_fast_sync_cache_seconds = self:readSetting("shelf_fast_sync_cache_seconds", DEFAULTS.shelf_fast_sync_cache_seconds)
    self.shelf_plan_batch_size = math.floor(tonumber(
        self:readSetting("shelf_plan_batch_size", DEFAULTS.shelf_plan_batch_size)
    ) or DEFAULTS.shelf_plan_batch_size)
    if self.shelf_plan_batch_size < 10 then
        self.shelf_plan_batch_size = 10
    elseif self.shelf_plan_batch_size > 500 then
        self.shelf_plan_batch_size = 500
    end
    self.auto_sync_shelf_on_resume = self:readSetting("auto_sync_shelf_on_resume", DEFAULTS.auto_sync_shelf_on_resume)
    self.two_way_shelf_delete_sync = self:readSetting("two_way_shelf_delete_sync", DEFAULTS.two_way_shelf_delete_sync)
    self.shelf_use_original_filename = self:readSetting("shelf_use_original_filename", DEFAULTS.shelf_use_original_filename)
    self.delete_sdr_on_book_delete = self:readSetting("delete_sdr_on_book_delete", DEFAULTS.delete_sdr_on_book_delete)
    self.refresh_bookinfo_after_shelf_sync = self:readSetting("refresh_bookinfo_after_shelf_sync", DEFAULTS.refresh_bookinfo_after_shelf_sync)
    self.refresh_bookinfo_batch_size = math.floor(tonumber(
        self:readSetting("refresh_bookinfo_batch_size", DEFAULTS.refresh_bookinfo_batch_size)
    ) or DEFAULTS.refresh_bookinfo_batch_size)
    if self.refresh_bookinfo_batch_size < 1 then
        self.refresh_bookinfo_batch_size = 1
    elseif self.refresh_bookinfo_batch_size > 200 then
        self.refresh_bookinfo_batch_size = 200
    end
    self.auto_update_enabled = self:readSetting("auto_update_enabled", DEFAULTS.auto_update_enabled)
    self.check_update_on_startup = self:readSetting("check_update_on_startup", DEFAULTS.check_update_on_startup)
    self.update_channel = normalizeUpdateChannel(self:readSetting("update_channel", DEFAULTS.update_channel))
    self.update_repo = self:readSetting("update_repo", DEFAULTS.update_repo)
    self.allow_prerelease_updates = self:readSetting("allow_prerelease_updates", DEFAULTS.allow_prerelease_updates)
    self.metadata_sync_enabled = self:readSetting("metadata_sync_enabled", DEFAULTS.metadata_sync_enabled)
    self.rating_sync_enabled = self:readSetting("rating_sync_enabled", DEFAULTS.rating_sync_enabled)
    self.annotations_sync_enabled = self:readSetting("annotations_sync_enabled", DEFAULTS.annotations_sync_enabled)
    self.bookmarks_sync_enabled = self:readSetting("bookmarks_sync_enabled", DEFAULTS.bookmarks_sync_enabled)
    self.metadata_retry_max = self:readSetting("metadata_retry_max", DEFAULTS.metadata_retry_max)

    if self.shelf_sync then
        self.shelf_sync.pending_sync = self.pending_sync
        self.shelf_sync.deletion = self.deletion
        self.shelf_sync.plugin = self
        self.shelf_sync.pending_shelf_removal_retry_cooldown_seconds = self.pending_shelf_removal_retry_cooldown_seconds
    end

    self:refreshApiClient()
    self:syncFirstRunSetupState()
    if self.updater and type(self.updater.init) == "function" then
        self.updater:init(self.plugin_dir, self.db, {
            allow_prerelease = self.allow_prerelease_updates,
            update_repo = self.update_repo,
        })
    end
    if self.updater and type(self.updater.setAllowPrerelease) == "function" then
        self.updater:setAllowPrerelease(self.allow_prerelease_updates)
    end
    self:registerDispatcherActions()
    self:maybeCheckForUpdatesOnStartup()
    self:maybePromptFirstRunSetup()
    self:installShelfBookInfoHook()
    self:processDeviceDebugCommandFile("init")
    self:scheduleOpenDocumentSession("init")
    return true
end

local function hasValue(value)
    return value ~= nil and value ~= "" and value ~= false
end

function Grimmlink:findPdfShelfMetadata(path)
    if not self.enabled or not self.db or type(path) ~= "string" or not path:lower():match("%.pdf$") then
        return
    end
    local lookup = self.db.getShelfSyncEntryByLocalPath
    if not lookup then return end
    local row = lookup(self.db, path, true)
    if row and hasValue(row.remote_series_name) then return row end

    local paths = { [path] = true }
    local function try(candidate)
        if not candidate or paths[candidate] then return end
        paths[candidate] = true
        local other = lookup(self.db, candidate, true)
        if other and hasValue(other.remote_series_name) then return other end
        row = row or other
    end
    local normalized = Util and Util.normalizePath and Util.normalizePath(path) or path
    local found = try(normalized)
    if found then return found end
    if realpath then
        local resolved = realpath(normalized)
        found = try(resolved)
        if found then return found end
        -- Android can expose the same storage through all of these roots. Check the
        -- resolved root first to avoid mixing files between profiles or storage volumes.
        if resolved then
            for _, alias in ipairs({ "/sdcard", "/mnt/sdcard", "/storage/self/primary" }) do
                local root = realpath(alias)
                if root and resolved:sub(1, #root + 1) == root .. "/" then
                    found = try(alias .. resolved:sub(#root + 1))
                    if found then return found end
                end
            end
        end
    end
    return row
end

local function fillPdfShelfMetadata(props, entry)
    if not hasValue(props.series) then props.series = entry.remote_series_name end
    if props.series == entry.remote_series_name and not hasValue(props.series_index) then
        props.series_index = entry.remote_series_number
    end
    if not hasValue(props.language) then props.language = entry.remote_language end
end

function Grimmlink:installShelfBookInfoHook()
    local bookinfo = self.ui and self.ui.bookinfo
    if self._shelf_bookinfo_hook or not bookinfo or type(bookinfo.show) ~= "function"
        or type(bookinfo.getDocProps) ~= "function" then
        return
    end
    local original = bookinfo.show
    self._shelf_bookinfo_hook = true
    bookinfo.show = function(widget, target, props)
        local path = type(target) == "table" and target:readSetting("doc_path") or target
        local entry = self:findPdfShelfMetadata(path)
        if entry then
            local merged = {}
            for key, value in pairs(props or widget:getDocProps(path) or {}) do
                merged[key] = value
            end
            fillPdfShelfMetadata(merged, entry)
            props = merged
        end
        return original(widget, target, props)
    end
end

function Grimmlink:onReaderReady()
    self:ensureMainMenuRegistered()
    if not self.enabled then return end
    local document = self.ui and self.ui.document
    local props = self.ui and self.ui.doc_props
    if document and document.is_pdf and props then
        local entry = self:findPdfShelfMetadata(document.file)
        if entry then fillPdfShelfMetadata(props, entry) end
    end
    self:scheduleOpenDocumentSession("reader_ready")
end

function Grimmlink:scheduleOpenDocumentSession(reason)
    if not self.enabled then
        return
    end
    local attempts = 0
    local function start_when_document_is_ready()
        if not self.enabled then
            return
        end
        if self.ui and self.ui.document and self.ui.document.file then
            self:startSession()
            if reason then
                self:processDeviceDebugCommandFile(reason)
            end
            return
        end
        attempts = attempts + 1
        if attempts < 6 and UIManager and type(UIManager.scheduleIn) == "function" then
            UIManager:scheduleIn(0.5, start_when_document_is_ready)
        end
    end
    if UIManager and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(0.5, start_when_document_is_ready)
    else
        start_when_document_is_ready()
    end
end

function Grimmlink:onEndOfBook()
    self:invokeSafely("end of book reading completion", function()
        if not self.current_session or self.current_session.tracking_enabled == false then
            return
        end
        local context = self:getReadingCompletionContext()
        if not context then
            return
        end
        local snapshot = self:getCurrentProgressSnapshot(
            context.file_hash,
            context.file_path,
            context.book_id,
            context.book_file_id
        )
        self:scheduleReadingCompletionPrompt(context, snapshot, {
            prompt_source = "end_of_book",
            wait_for_koreader_end_dialog = true,
            initial_delay_seconds = READING_COMPLETION_END_DIALOG_INITIAL_DELAY_SECONDS,
        })
    end, {}, { silent = true })
end

function Grimmlink:onAnnotationsModified()
    if self._applying_remote_metadata or not self.enabled or not self.metadata_sync_enabled then
        return
    end
    local session = self.current_session
    self:runAfterUiSettles(function()
        if self.current_session ~= session then return end
        local queued = self:extractAndQueueCurrentMetadata("annotations-modified")
        local queued_count = queued and queued.queued and tonumber(queued.queued.queued) or 0
        if queued_count > 0 and self:isOnline() then
            self:schedulePendingSync("annotations modified metadata sync", 0.75, {
                metadata_limit = 20,
            })
        end
    end)
end

function Grimmlink:onCloseDocument()
    self:invokeSafely("close document", function()
        self:endSession({ reason = "close" })
    end, {}, { silent = true })
end

local function resetRoute(api)
    if not api then return end
    api.route_epoch = (api.route_epoch or 0) + 1
    api.route_result, api.route_retry = nil, nil
end

function Grimmlink:onSuspend()
    resetRoute(self.api)
    if self._pending_job then self._pending_job.dispose() end
    self._resume_generation=nil
    self:invokeSafely("suspend document", function()
        self:endSession({ reason = "suspend" })
    end, {}, { silent = true })
end

function Grimmlink:allowBackgroundShelf()
    if not self:activePair() then return true end
    local ok,low=pcall(function()
        local power=require("device"):getPowerDevice()
        return power:getCapacity()<=15 and not power:isCharging()
    end)
    return not (ok and low)
end

function Grimmlink:onResume()
    self:ensureMainMenuRegistered()
    resetRoute(self.api)
    self._last_resume_at = nowUtc()
    self:scheduleOpenDocumentSession("resume")

    local generation={}
    self._resume_generation=generation
    local run_resume_network_tasks = function()
        if self._resume_generation~=generation then return end
        -- Some Android launches restore directly into the last document without
        -- delivering the reader-ready callback to external widgets. Recreate the
        -- document session here so the normal delayed open-progress pull runs.
        if self.enabled and self.ui and self.ui.document and self.ui.document.file and not self.current_session then
            self:startSession()
        end
        if self:activePair() and not self:isOnline() and (generation.attempts or 0)<3 then
            generation.attempts=(generation.attempts or 0)+1
            UIManager:scheduleIn(2^generation.attempts,generation.retry)
            return
        end
        self:refreshApiClient(true)
        if self:isOnline() and self.sync_on_network_connected == true then
            self:schedulePendingSync("resume pending sync", 0.75, {
                progress_limit = 10,
                session_limit = 25,
                metadata_limit = 20,
                followup_rounds = 2,
                followup_delay_seconds = 1.0,
                respect_cooldown = true,
                cooldown_seconds = tonumber(self.network_sync_cooldown_seconds) or DEFAULTS.network_sync_cooldown_seconds,
            })
        end
    end

    generation.retry=run_resume_network_tasks
    if UIManager and type(UIManager.scheduleIn) == "function" then
        UIManager:scheduleIn(tonumber(self.resume_refresh_delay_seconds) or 1.0, run_resume_network_tasks)
    else
        run_resume_network_tasks()
    end

    if self.auto_sync_shelf_on_resume then
        local function run_shelf_sync()
            if self._resume_generation~=generation or not self.enabled then return end
            if self:isOnline() then
                if self:allowBackgroundShelf() then self:syncShelfNow(true) end
            elseif self:activePair() and (generation.shelf_attempts or 0)<3 then
                generation.shelf_attempts=(generation.shelf_attempts or 0)+1
                UIManager:scheduleIn(2^generation.shelf_attempts,run_shelf_sync)
            end
        end
        if UIManager and type(UIManager.scheduleIn) == "function" then
            UIManager:scheduleIn(tonumber(self.resume_shelf_sync_delay_seconds) or 4.0, run_shelf_sync)
        else
            run_shelf_sync()
        end
    end

    self:processDeviceDebugCommandFile("resume")
end

function Grimmlink:onNetworkConnected()
    resetRoute(self.api)
    local grace_seconds = tonumber(self.resume_network_grace_seconds) or 12
    if self._last_resume_at and grace_seconds > 0 and (nowUtc() - self._last_resume_at) < grace_seconds then
        return
    end
    self:refreshApiClient(true)
    if self.sync_on_network_connected == true then
        self:schedulePendingSync("network connected pending sync", 0.75, {
            progress_limit = 10,
            session_limit = 25,
            metadata_limit = 20,
            followup_rounds = 2,
            followup_delay_seconds = 1.0,
            respect_cooldown = true,
            cooldown_seconds = tonumber(self.network_sync_cooldown_seconds) or DEFAULTS.network_sync_cooldown_seconds,
        })
    end
end

function Grimmlink:onExit()
    self:endSession({ reason = "exit" })
end

function Grimmlink:onTeardown()
    if self._pending_job then self._pending_job.dispose() end
    self._resume_generation=nil
    self:clearTabItemsCache()
end

end

return M
