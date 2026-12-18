local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local ConfirmBox = deps.ConfirmBox
    local ButtonDialog = deps.ButtonDialog
    local Device = deps.Device
    local SocketHandoff = deps.SocketHandoff
    local InfoMessage = deps.InfoMessage
    local NetworkMgr = deps.NetworkMgr
    local UIManager = deps.UIManager
    local _ = deps._
    local T = deps.T
    local formatUrlForDisplay = deps.formatUrlForDisplay
    local normalizeNickname = deps.normalizeNickname
    local normalizeSsid = deps.normalizeSsid
    local nowUtc = deps.nowUtc
    local safeToString = deps.safeToString

local function normalizeConnectionUrl(value)
    local url = safeToString(value):match("^%s*(.-)%s*$"):gsub("/+$", "")
    if url == "http:" or url == "https:" then return "" end
    return url
end
function Grimmlink:getCurrentSSID()
    if not NetworkMgr then
        return nil
    end
    local candidates = {
        function()
            if type(NetworkMgr.getCurrentNetwork) ~= "function" then
                return nil
            end
            local nw = NetworkMgr:getCurrentNetwork()
            if type(nw) == "table" then
                return nw.ssid
                    or nw.SSID
                    or nw.essid
                    or nw.ESSID
                    or nw.wifi_ssid
                    or nw.wifiSSID
                    or nw.network_name
                    or nw.networkName
                    or nw.name
            end
            if type(nw) == "string" then
                return nw
            end
            return nil
        end,
        function()
            if type(NetworkMgr.getCurrentSSID) == "function" then
                return NetworkMgr:getCurrentSSID()
            end
            return nil
        end,
        function()
            if type(NetworkMgr.getSSID) == "function" then
                return NetworkMgr:getSSID()
            end
            return nil
        end,
    }
    for _, candidate in ipairs(candidates) do
        local ok, ssid = pcall(candidate)
        if ok then
            local normalized = normalizeSsid(ssid)
            if normalized ~= "" then
                return normalized
            end
        end
    end
    return nil
end

function Grimmlink:resolveServerUrl(force_refresh, prefer_local)
    local _force_refresh = force_refresh
    if _force_refresh then
        -- Keep parameter for explicit caller intent; resolution is currently always refreshed.
    end
    local local_url = normalizeConnectionUrl(self.server_url)
    local remote_url = normalizeConnectionUrl(self.remote_url)
    if self.connection_mode=="local" then remote_url="" end
    if self.connection_mode=="remote" then local_url="" end
    local current_ssid
    if not (self.activePair and self:activePair()) then current_ssid=self:getCurrentSSID() end
    if current_ssid and current_ssid~="" and self.last_resolved_ssid~=current_ssid then
        self._local_fail_cooldown_until=0
        if self.api then self.api._last_primary_failure=nil end
    end
    local now_ts = nowUtc()
    local local_fail_cooldown = tonumber(self.local_fail_cooldown_seconds) or 60
    local fallback_until = tonumber(self._local_fail_cooldown_until) or 0
    local recent_local_failure = false

    if self.api and type(self.api.getLastPrimaryFailure) == "function" then
        local failure = self.api:getLastPrimaryFailure()
        if type(failure) == "table"
            and safeToString(failure.url) == local_url
            and tonumber(failure.at) ~= nil
            and ((now_ts - tonumber(failure.at)) <= local_fail_cooldown) then
            recent_local_failure = true
        end
    end

    local selected_url = local_url
    local selected_source = "local"
    local reason = "default_local"

    local remembered=current_ssid and self._working_routes and self._working_routes[current_ssid]
    if remembered and remembered.remote==remote_url and remote_url~="" and not prefer_local
        and remembered.until_ts>now_ts and self.connection_mode~="local" then
        selected_url,selected_source,reason=remote_url,"remote","last_success"
    elseif local_url == "" and remote_url ~= "" then
        selected_url = remote_url
        selected_source = "remote"
        reason = "local_url_missing"
    elseif remote_url == "" then
        selected_url = local_url
        selected_source = local_url ~= "" and "local" or "unknown"
        reason = "remote_url_missing"
    elseif remote_url ~= "" and not prefer_local and (recent_local_failure or fallback_until > now_ts) then
        selected_url = remote_url
        selected_source = "fallback"
        reason = recent_local_failure and "local_recently_failed" or "local_fail_cooldown_active"
    elseif local_url == "" and remote_url ~= "" then
        selected_url = remote_url
        selected_source = "remote"
        reason = "local_url_missing"
    else
        selected_url = local_url
        selected_source = "local"
        reason = "local_first_policy"
    end

    local previous_url = safeToString(self.active_url)
    local previous_source = safeToString(self.active_url_source)
    local changed = (previous_url ~= selected_url) or (previous_source ~= selected_source)

    self.active_url = selected_url
    self.active_url_source = selected_source
    self.last_url_switch_reason = reason
    self.last_resolved_ssid = current_ssid
    self.last_resolved_ssid_redacted = self:redactSSID(current_ssid)
    if changed then
        self.last_url_switch_at = nowUtc()
        if selected_source == "local" then
            self:logInfo("GrimmLink network changed: using Local URL (reason=", reason, ", ssid=", self:redactSSID(current_ssid), ")")
        elseif selected_source == "remote" then
            self:logInfo("GrimmLink network changed: using Remote URL (reason=", reason, ", ssid=", self:redactSSID(current_ssid), ")")
        else
            self:logInfo("GrimmLink network changed: fallback policy active (reason=", reason, ", ssid=", self:redactSSID(current_ssid), ")")
        end
    end
    return selected_url
end

function Grimmlink:refreshApiClient(force_refresh, prefer_local)
    if self:isApiReady() then
        local primary = self:resolveServerUrl(force_refresh, prefer_local)
        self.api:init(primary, self.username, self.password, self.debug_logging)
        self.api.device_id = self.device_id
        local local_timeout = tonumber(self.local_request_timeout_seconds) or 2
        local remote_timeout = tonumber(self.remote_request_timeout_seconds) or 1
        if local_timeout < 1 then local_timeout = 1 end
        if remote_timeout < 1 then remote_timeout = 1 end
        if self.active_url_source == "remote" or self.active_url_source == "fallback" then
            self.api.timeout = remote_timeout
        else
            self.api.timeout = local_timeout
        end
        self.api.fallback_timeout = remote_timeout
        if self.connection_mode~="local" and self.remote_url ~= "" and self.server_url ~= "" and type(self.api.setFallbackUrl) == "function" then
            -- Avoid remote->local fallback because it doubles blocking timeout and
            -- can freeze UI when remote is down.
            if self.active_url_source == "local" then
                self.api:setFallbackUrl(normalizeConnectionUrl(self.remote_url))
            else
                self.api:setFallbackUrl(nil)
            end
        end
        if self.attachPair then self:attachPair() end
        return true
    end
    return false
end

function Grimmlink:configureServerUrl()
    local current_value = safeToString(self.server_url)
    if current_value == "" then
        current_value = "http://"
    end
    self:showTextInput(_("Local URL (home network)"), current_value, "http://192.168.1.100:8085", false, function(value)
        local normalized = normalizeConnectionUrl(value)
        self:saveSetting("server_url", normalized)
        self:refreshApiClient()
        self:showTextInput(
            _("Home URL Nickname (optional)"),
            safeToString(self.local_url_nickname),
            _("Example: Home API"),
            false,
            function(nickname)
                self:saveSetting("local_url_nickname", normalizeNickname(nickname))
                self:showMessage(_("Local URL settings saved"), 2)
            end
        )
    end)
end

function Grimmlink:configureRemoteUrl()
    local current_value = safeToString(self.remote_url)
    if current_value == "" then
        current_value = "http://"
    end
    self:showTextInput(_("Remote URL (external)"), current_value, "https://grimmory.example.com", false, function(value)
        local normalized = normalizeConnectionUrl(value)
        self:saveSetting("remote_url", normalized)
        self:refreshApiClient()
        self:showTextInput(
            _("Remote URL Nickname (optional)"),
            safeToString(self.remote_url_nickname),
            _("Example: Public API"),
            false,
            function(nickname)
                self:saveSetting("remote_url_nickname", normalizeNickname(nickname))
                self:showMessage(_("Remote URL settings saved"), 2)
            end
        )
    end)
end

function Grimmlink:configureUsername()
    self:showTextInput(_("KOSync username"), self.username, _("Enter the KOSync username from Grimmory"), false, function(value)
        self:saveSetting("username", safeToString(value))
        self:showMessage(_("Username saved"), 2)
    end)
end

function Grimmlink:configurePassword()
    self:showTextInput(_("KOSync password"), self.password, _("Enter the plain KOSync password from Grimmory"), true, function(value)
        self:saveSetting("password", safeToString(value))
        self:showMessage(_("Password saved"), 2)
    end)
end

function Grimmlink:promptTestConnectionAfterSetup()
    local dialog = ConfirmBox:new{
        text = _("Connection settings saved.\n\nTest connection now?"),
        ok_text = _("Test now"),
        ok_callback = function()
            self:testConnection()
        end,
        cancel_text = _("Later"),
    }
    UIManager:show(dialog)
end

function Grimmlink:saveConnectionSettings(server_url, username, password, remote_or_opts, maybe_opts)
    local remote_url = self.remote_url or ""
    local local_url_nickname = self.local_url_nickname or ""
    local remote_url_nickname = self.remote_url_nickname or ""
    local opts = maybe_opts
    if type(remote_or_opts) == "table" and opts == nil then
        opts = remote_or_opts
    elseif type(remote_or_opts) == "string" then
        remote_url = remote_or_opts
    end
    opts = opts or {}
    if type(opts.local_url_nickname) == "string" then
        local_url_nickname = opts.local_url_nickname
    end
    if type(opts.remote_url_nickname) == "string" then
        remote_url_nickname = opts.remote_url_nickname
    end
    local normalized_url = normalizeConnectionUrl(server_url)
    local normalized_remote = normalizeConnectionUrl(remote_url)
    self:saveSetting("server_url", normalized_url)
    self:saveSetting("remote_url", normalized_remote)
    self:saveSetting("local_url_nickname", normalizeNickname(local_url_nickname))
    self:saveSetting("remote_url_nickname", normalizeNickname(remote_url_nickname))
    self:saveSetting("username", safeToString(username))
    self:saveSetting("password", safeToString(password))
    if self:isConnectionConfigured() then
        self:markFirstRunSetupCompleted()
    end
    if type(opts.on_saved) == "function" then
        opts.on_saved()
    end
    if opts.prompt_test ~= false then
        self:promptTestConnectionAfterSetup()
    end
end

function Grimmlink:isConnectionConfigured()
    if self.activePair and self:activePair() then return true end
    return safeToString(self.server_url) ~= ""
        and safeToString(self.username) ~= ""
        and safeToString(self.password) ~= ""
end

function Grimmlink:configureConnection()
    local pending = {
        server_url = self.server_url or "",
        remote_url = self.remote_url or "",
        local_url_nickname = self.local_url_nickname or "",
        remote_url_nickname = self.remote_url_nickname or "",
        username = self.username or "",
        password = self.password or "",
    }

    local pending_local = safeToString(pending.server_url)
    if pending_local == "" then
        pending_local = "http://"
    end
    self:showTextInput(_("Local URL (home network)"), pending_local, "http://192.168.1.100:8085", false, function(server_url)
        pending.server_url = safeToString(server_url)
        self:showTextInput(_("Home URL Nickname (optional)"), pending.local_url_nickname, _("Example: Home API"), false, function(local_nickname)
            pending.local_url_nickname = normalizeNickname(local_nickname)
            local pending_remote = safeToString(pending.remote_url)
            if pending_remote == "" then
                pending_remote = "http://"
            end
            self:showTextInput(_("Remote URL (external)"), pending_remote, "https://grimmory.example.com", false, function(remote_url)
                pending.remote_url = safeToString(remote_url)
                self:showTextInput(_("Remote URL Nickname (optional)"), pending.remote_url_nickname, _("Example: Public API"), false, function(remote_nickname)
                    pending.remote_url_nickname = normalizeNickname(remote_nickname)
                    self:showTextInput(_("KOSync username"), pending.username, _("Enter the KOSync username from Grimmory"), false, function(username)
                        pending.username = safeToString(username)
                        self:showTextInput(_("KOSync password"), pending.password, _("Enter the plain KOSync password from Grimmory"), true, function(password)
                            pending.password = safeToString(password)
                            self:saveConnectionSettings(pending.server_url, pending.username, pending.password, pending.remote_url, {
                                local_url_nickname = pending.local_url_nickname,
                                remote_url_nickname = pending.remote_url_nickname,
                                prompt_test = false,
                                on_saved = function()
                                    self:promptTestConnectionAfterSetup()
                                end,
                            })
                        end)
                    end)
                end)
            end)
        end)
    end)
end

function Grimmlink:tryEnableNetworkConnection()
    if not NetworkMgr then
        return false
    end

    local methods = {
        "turnOnWifi",
        "enableWifi",
        "enableNetwork",
        "connect",
        "reconnect",
    }
    for _, name in ipairs(methods) do
        if type(NetworkMgr[name]) == "function" then
            local ok, result = pcall(NetworkMgr[name], NetworkMgr)
            if ok and result ~= false then
                return true
            end
        end
    end
    return false
end

function Grimmlink:maybePromptEnableWifiForManualSync()
    if self:isOnline() then
        return true
    end

    if self.ask_wifi_before_sync ~= true then
        self:showMessage(_("No network connection"), 3)
        return false
    end

    local asked = false
    self:showConfirmAction(
        _("No network connection.\nEnable Wi-Fi and try sync again?"),
        _("Enable Wi-Fi"),
        function()
            local enabled = self:tryEnableNetworkConnection()
            if enabled then
                self:showMessage(_("Trying to enable network..."), 2)
                self:schedulePendingSync("manual sync after network", 2.0, {
                    progress_limit = 20,
                    session_limit = 50,
                    respect_cooldown = false,
                })
            else
                self:showMessage(_("No network connection"), 3)
            end
        end
    )
    asked = true
    return not asked
end

function Grimmlink:getActiveSourceLabel(active_source)
    local source = safeToString(active_source)
    if source == "local" then
        return _("Local")
    elseif source == "remote" then
        return _("Remote")
    elseif source == "fallback" then
        return _("Remote")
    end
    return _("Unknown")
end

function Grimmlink:getTargetDisplayLabel(active_source)
    local source = safeToString(active_source)
    local nickname = ""
    if source == "local" then
        nickname = normalizeNickname(self.local_url_nickname)
    elseif source == "remote" or source == "fallback" then
        nickname = normalizeNickname(self.remote_url_nickname)
    end
    if nickname ~= "" then
        return nickname
    end
    return self:getActiveSourceLabel(source)
end

function Grimmlink:getSocketHandoff(api, interactive)
    if SocketHandoff and Device and type(Device.isAndroid) == "function" and Device:isAndroid()
        and UIManager and type(UIManager.scheduleIn) == "function"
        and (interactive or self:canRunAdapterTask())
        and SocketHandoff.supports(api.server_url) then
        return SocketHandoff
    end
end

function Grimmlink:runSocketHandoffJob(execute, finish, trap_widget)
    local queue = self._handoff_queue or {}
    self._handoff_queue = queue
    local cancelled = false
    local worker_trap = {}
    if trap_widget then
        trap_widget.dismiss_callback = function()
            cancelled = true
            if worker_trap.dismiss_callback then worker_trap.dismiss_callback() end
        end
    end
    queue[#queue + 1] = function(next_job)
        local function finish_job(completed, result)
            if trap_widget then trap_widget.dismiss_callback = nil end
            -- Advance even when the request callback raises an error.
            UIManager:scheduleIn(0.01, next_job)
            return finish(completed, result)
        end

        local thread = coroutine.create(function()
            return execute(function(work)
                return coroutine.yield(work)
            end, function() return cancelled end)
        end)
        local function step(...)
            local ok, result = coroutine.resume(thread, ...)
            if ok and coroutine.status(thread) ~= "dead" then
                if type(result) == "function" then
                    if cancelled then
                        UIManager:scheduleIn(0.01, function() step(false) end)
                    else
                        local delivered = false
                        local function worker_done(...)
                            if delivered then return end
                            delivered = true
                            worker_trap.dismiss_callback = nil
                            step(...)
                        end
                        local launched = pcall(self.runAdapterTask, self, result, worker_done, worker_trap)
                        if not launched and not delivered then
                            worker_done(false, {error = "HTTP worker launch failed"})
                        end
                    end
                else
                    UIManager:scheduleIn(0.01, step)
                end
                return
            end
            return finish_job(not cancelled, ok and result or nil)
        end
        self:runAfterUiSettles(function()
            if cancelled then return finish_job(false) end
            step()
        end)
    end
    if #queue == 1 then
        local function advance()
            table.remove(queue, 1)
            if queue[1] then queue[1](advance) end
        end
        queue[1](advance)
    end
    return true
end

local allowedTraceResults = {
    ["connected"] = true,
    ["timeout"] = true,
    ["connection refused"] = true,
    ["unreachable"] = true,
    ["connection closed"] = true,
    ["cancelled"] = true,
    ["HTTP worker launch failed"] = true,
    ["HTTP worker did not complete"] = true,
    ["HTTP worker returned no result"] = true,
    ["HTTP worker failed"] = true,
    ["response cache unavailable"] = true,
    ["control response too large"] = true,
}

local function reportSyncRequest(log, operation, source, elapsed, outcome, result)
    if not log or type(log.saveSyncReport) ~= "function" then return end
    local route = source == "local" or source == "remote" or source == "fallback"
    local lines = {
        "GrimmLink sync",
        "Operation: " .. operation,
        "Result: " .. outcome,
        "Route: " .. (route and source or "unknown"),
        "Duration: " .. elapsed .. "s",
    }
    if result then
        if result.queue_wait then lines[#lines + 1] = "Queue wait: " .. result.queue_wait .. "s" end
        if result.auth_state then lines[#lines + 1] = "Auth: " .. result.auth_state end
        if type(result.code) == "number" then lines[#lines + 1] = "HTTP status: " .. result.code end
        for _, line in ipairs(result.details and result.details.handoff_trace or {}) do
            lines[#lines + 1] = line
        end
    end
    pcall(log.saveSyncReport, log, table.concat(lines, "\n"))
end

function Grimmlink:runAdapterRequest(request, on_done, trap_widget, disable_fallback, interactive, operation)
    local api = self.api
    local worker_api = setmetatable({}, getmetatable(api))
    for key, value in pairs(api) do
        worker_api[key] = value
    end
    worker_api.receipt_db=nil -- database belongs to the main process
    if disable_fallback then
        worker_api.fallback_url = nil
    end
    local server_url, remote_url = self.server_url, self.remote_url
    local username, password = self.username, self.password
    local revision = api.session_context_revision
    local route_epoch = api.route_epoch
    local expected_token = api.session_token
    local previous_attempt = api._last_auth_attempt
    local transport = self:getSocketHandoff(worker_api, interactive)
    local trace, used_main_http = {}, false
    local queued_at, route_source = nowUtc(), self.active_url_source

    local function routeStillCurrent()
        return self.api == api and api.server_url == worker_api.server_url
            and api.session_context_revision == revision
            and self.server_url == server_url and self.remote_url == remote_url
            and self.username == username and self.password == password
    end

    local function adoptSession(token, expires_at)
        if routeStillCurrent() and api.session_token == expected_token then
            api.session_token = token
            api.session_expires_at = expires_at
            expected_token = token
        end
    end

    local function execute(run_worker, cancelled)
        local auth_attempt, auth_state
        local queue_wait = math.max(0, nowUtc() - queued_at)
        local original_token = worker_api.session_token
        if transport then
            if not routeStillCurrent() then return nil end
            expected_token = api.session_token
            original_token = expected_token
            worker_api.session_token = original_token
            worker_api.session_expires_at = api.session_expires_at
        end

        if worker_api.hasActiveSession and worker_api:hasActiveSession() then auth_state = "existing session" end
        local test_auth = worker_api.testAuth
        if test_auth then
            worker_api.testAuth = function(client, timeout)
                local attempt = transport and api._last_auth_attempt
                -- Work queued before this attempt shares its failure. A new
                -- user action, or a different fallback route, can try again.
                if attempt and attempt ~= previous_attempt and not attempt.success
                    and attempt.fallback_url == client.fallback_url then
                    auth_state = "shared sign-in failure"
                    return false, attempt.response, attempt.code, attempt.details
                end
                local success, response, code, details = test_auth(client, timeout)
                auth_state = success and "sign-in succeeded" or "sign-in failed"
                auth_attempt = {
                    success = success, response = not success and response or nil,
                    code = code, details = details, fallback_url = client.fallback_url,
                }
                if transport and routeStillCurrent() then
                    api._last_auth_attempt = auth_attempt
                    if success and not (details and details.used_fallback) and client.session_token then
                        adoptSession(client.session_token, client.session_expires_at)
                    end
                end
                return success, response, code, details
            end
        end

        if transport then
            worker_api.route_pause=function()
                coroutine.yield("continue")
                return cancelled() or not routeStillCurrent()
            end
            worker_api.request_transport = function(req, timeout)
                if not routeStillCurrent() then
                    return nil, "connection settings changed"
                end
                local function record(label, stage, ms, result)
                    if #trace >= 20 then table.remove(trace, 1) end
                    local status = type(result) == "number" or allowedTraceResults[result]
                    local line = string.format("%s / %s / %dms / %s",
                        label, stage, ms, status and tostring(result) or "request failed")
                    trace[#trace + 1] = line
                    self:logDbg("GrimmLink transport:", line)
                end
                -- Paint the loading message and handle input before opening the socket.
                coroutine.yield("continue")
                if cancelled() or not routeStillCurrent() then
                    return nil, "cancelled"
                end
                local can_use_main = interactive and (not transport.supports or transport.supports(req.url))
                if not can_use_main or self:canRunAdapterTask() then
                    local budget = interactive and math.min(timeout, 15) or timeout
                    local result, code, headers, safe_to_retry = transport.request(
                        req, budget, run_worker, cancelled, record, interactive, worker_api.route_pause)
                    if not safe_to_retry or not can_use_main or cancelled() or not routeStillCurrent() then
                        return result, code, headers
                    end
                    -- This failure occurred before the HTTP request was sent.
                    coroutine.yield("continue")
                end
                if cancelled() or not routeStillCurrent() then
                    return nil, "cancelled"
                end
                used_main_http = true
                return transport.requestInMain(req, timeout, cancelled, record)
            end
        end

        local success, response, code, details = request(worker_api)
        if not success then response = safeToString(response) end
        if transport then
            details = details or {}
            details.handoff_trace = trace
            details.main_http = used_main_http
        end
        return {
            route_result=worker_api.route_result, route_retry=worker_api.route_retry,
            success = success, response = response, code = code, details = details,
            queue_wait = queue_wait, auth_state = auth_state,
            session_token = worker_api.session_token, session_expires_at = worker_api.session_expires_at,
            session_cleared = original_token ~= nil and worker_api.session_token == nil,
            auth_succeeded = auth_attempt and auth_attempt.success,
            session_from_fallback = auth_attempt and auth_attempt.details and auth_attempt.details.used_fallback,
        }
    end

    local function finish(completed, result)
        local active = routeStillCurrent()
        if operation then
            local outcome = not active and "settings changed" or not completed and "cancelled"
                or result and result.success and "success" or "failed"
            reportSyncRequest(self.file_logger, operation, route_source, math.max(0, nowUtc() - queued_at),
                outcome, result)
        end
        if not completed or not active then
            return on_done(nil)
        end
        if not result then
            return on_done(false, _("Background Adapter request returned no result"))
        end
        -- A write can finish successfully after Wi-Fi changes. Accept its result
        -- without reviving the previous network's cached route or backoff.
        if api.reader_route and api.route_epoch == route_epoch then
            api.route_result,api.route_retry=result.route_result,result.route_retry
            if result.route_result then self.active_url_source=result.route_result.source end
        end
        if result.session_cleared or (not result.session_from_fallback and (result.auth_succeeded
            or (result.success and not (result.details and result.details.used_fallback)))) then
            adoptSession(result.session_token, result.session_expires_at)
        end
        return on_done(result.success, result.response, result.code, result.details)
    end
    if transport then return self:runSocketHandoffJob(execute, finish, trap_widget) end
    return self:runAdapterTask(execute, finish, trap_widget)
end

local function buildShareableConnectionReport(success, elapsed, source, code, details, category)
    local known_route = source == "local" or source == "remote" or source == "fallback"
    local route = known_route and source or "unknown"
    details = details or {}
    local lines = {
        "GrimmLink connection test",
        "Result: " .. (success and "success" or "failed"),
        "Route: " .. route,
        "Duration: " .. tostring(elapsed) .. "s",
    }
    if details.handoff_trace then
        lines[#lines + 1] = "Transport: " .. (details.main_http and "Main LuaSocket" or "Socket handoff")
    end
    if details.connection_stage == "session_check" or details.connection_stage == "session_create" then
        lines[#lines + 1] = "Step: " .. details.connection_stage
    end
    if type(code) == "number" then lines[#lines + 1] = "HTTP status: " .. code end
    if type(category) == "string" and category:match("^[a-z0-9_]+$") then
        lines[#lines + 1] = "Failure: " .. category
    end
    if details.local_attempt then
        lines[#lines + 1] = "Local attempt: transport failure"
        for _, trace in ipairs(details.local_attempt.handoff_trace or {}) do
            lines[#lines + 1] = "local / " .. trace
        end
    end
    for _, trace in ipairs(details.handoff_trace or {}) do lines[#lines + 1] = trace end
    return table.concat(lines, "\n")
end

local function rememberLocalConnectionFailure(plugin)
    local cooldown = math.max(1, tonumber(plugin.local_fail_cooldown_seconds) or 60)
    plugin._local_fail_cooldown_until = nowUtc() + cooldown
end

function Grimmlink:rememberAdapterFeatures(features)
    if type(features) ~= "table" then return end
    self._adapter_features = { features = features, url = self.active_url or self.server_url,
        username = self.username, expires = nowUtc() + 300 }
    if self.clearTabItemsCache then self:clearTabItemsCache() end
end

function Grimmlink:adapterFeatures()
    local cache = self._adapter_features
    if cache and cache.url == (self.active_url or self.server_url) and cache.username == self.username
        and cache.expires > nowUtc() then return cache.features end
end

function Grimmlink:testConnection(diagnostics_mode)
    if self._connection_test_running then return false end
    local show_diagnostics = diagnostics_mode == true
    if not self:requireReady({ require_api = true }) then
        return false
    end

    if not self:isOnline() then
        self:showConnectionReport(_("No network connection"), nil, 3,
            buildShareableConnectionReport(false, 0, self.active_url_source, nil, nil, "no_wifi"))
        return false
    end

    if not self:refreshApiClient(true, not self:activePair()) then
        self:showConnectionReport(_("Connection failed:\nAPI client not available"), nil, 4,
            buildShareableConnectionReport(false, 0, self.active_url_source, nil, nil, "api_unavailable"))
        return false
    end

    self._connection_test_running = true
    local loading_widget = InfoMessage:new{
        text = _("Testing connection..."),
        timeout = 120,
    }
    UIManager:show(loading_widget)
    local started_at = nowUtc()

    local function testActiveRoute(local_attempt)
        local tested_url = normalizeConnectionUrl(self.active_url or self.server_url)
        local current_ssid = self.last_resolved_ssid
        if not self:activePair() then current_ssid=current_ssid or self:getCurrentSSID() end
        local active_source = self.active_url_source or "unknown"
        local route_reason = self.last_url_switch_reason
        local remote_url = normalizeConnectionUrl(self.remote_url)
        local can_fallback = not self.api.reader_route and self.connection_mode~="local" and not local_attempt and active_source == "local"
            and remote_url ~= "" and remote_url ~= tested_url

        return self:runAdapterRequest(function(api)
            local ok, response, code, details = api:checkConnection(30, 12, can_fallback)
            if ok and not api.device_token and api.getCapabilities then
                details = details or {}
                details.features = api:getCapabilities()
                if show_diagnostics and details.features and details.features.shelfDeltaV1
                    and details.features.magicShelfSync and api.getShelves then
                    details.magic_available=api:getShelves("magic")
                end
            end
            return ok, response, code, details
        end, function(success, response, code, details)
            if success == false and can_fallback and not code and details and details.transport_error then
                rememberLocalConnectionFailure(self)
                if self:refreshApiClient(true) and self.active_url == remote_url then
                    return testActiveRoute(details)
                end
            end

            if success and current_ssid and current_ssid~="" then
                self._working_routes=self._working_routes or {}
                self._working_routes[current_ssid]={remote=active_source~="local" and tested_url or nil,until_ts=nowUtc()+300}
            end
            if success and active_source == "local" then
                self._local_fail_cooldown_until = 0
                local failure = self.api and self.api._last_primary_failure
                if type(failure) == "table" and safeToString(failure.url) == tested_url then
                    self.api._last_primary_failure = nil
                end
            end

            self._connection_test_running = false
            loading_widget.dismiss_callback = nil
            UIManager:close(loading_widget)
            if success == nil then return false end
            if local_attempt then
                details = details or {}
                details.local_attempt = local_attempt
            end
            return self:reportConnectionTest(show_diagnostics, tested_url, current_ssid, active_source,
                route_reason, started_at, success, response, code, details)
        end, loading_widget, true, true)
    end
    return testActiveRoute()
end

function Grimmlink:showConnectionReport(text, details, timeout, report)
    local trace = details and details.handoff_trace
    if details and details.local_attempt then
        text = text .. "\n\n" .. _("Local URL did not respond. Tried Remote URL.")
    end
    local log = self.file_logger
    local can_save = report and log and type(log.saveConnectionReport) == "function"
    local function save()
        if can_save then return log:saveConnectionReport(report) end
    end
    local path = save()
    if path then
        text = text .. "\n\n" .. T(_("Log saved to: %1"), path)
    elseif can_save then
        text = text .. "\n\n" .. _("Could not save connection log")
    end
    if not ButtonDialog or (not trace and not can_save) then
        return self:showMessage(text, timeout)
    end
    if trace and #trace > 0 then text = text .. "\n\n" .. table.concat(trace, "\n") end
    local dialog
    local buttons = {}
    if can_save then
        buttons[#buttons + 1] = {
            text = _("Save log"),
            callback = function()
                local saved_path = save()
                if saved_path then
                    self:showMessage(T(_("Saved to %1"), saved_path), 5)
                else
                    self:showMessage(_("Could not save connection log"), 4)
                end
            end,
        }
    end
    buttons[#buttons + 1] = { text = _("Close"), callback = function() UIManager:close(dialog) end }
    dialog = ButtonDialog:new{ title = text, buttons = {buttons} }
    UIManager:show(dialog)
end

function Grimmlink:reportConnectionTest(show_diagnostics, tested_url, current_ssid, active_source,
        route_reason, started_at, success, response, code, details)
    local elapsed_seconds = math.max(0, nowUtc() - started_at)
    local stage = details and details.connection_stage
    if stage=="direct" then
        if not success then
            self._direct_status=nil
            local diagnosed = self:diagnoseConnectionFailure(tested_url, response, code, current_ssid, active_source)
            self.last_connection_test_at=nowUtc()
            self.last_connection_test_result="failed"
            self.last_connection_error_category=diagnosed.category
            self.last_connection_error_message_safe=diagnosed.safe_error
            local message = code==401 and _("Device access revoked. Pair this device again.")
                or _("No verified Adapter route. Check the Adapter URL, device pairing and Adapter 1.0.")
            if show_diagnostics then
                self:showConnectionReport(message, details, 5,
                    buildShareableConnectionReport(false, elapsed_seconds, active_source, code, details, diagnosed.category))
            else
                self:showMessage(message,5)
            end
            return false
        end
        active_source=details.route or active_source
        self._direct_status=response
        self:rememberAdapterFeatures(response.features)
        self.last_connection_test_at=nowUtc()
        self.last_connection_test_result="success"
        local upstream=response.upstream or {}
        local uploads=response.uploads or {}
        local checked=(tonumber(upstream.checkedAt) or 0)>0 and os.date("%H:%M:%S",upstream.checkedAt) or _("not checked")
        local lines={_("Adapter connected").." · "..tostring(response.version),
            self:getActiveSourceLabel(active_source).." · "..tostring(details.request_elapsed_ms or "?").." ms",
            "Grimmory · "..tostring(upstream.state or "unknown").." · "..checked,
            T(_("Adapter uploads: %1 pending"),uploads.pending or 0)}
        if show_diagnostics then
            lines[#lines+1]=T(_("Conflicts: %1 · Failed: %2"),uploads.conflict or 0,uploads.failed or 0)
        end
        self:showMessage(table.concat(lines,"\n"),6)
        return true
    end
    local stage_label = stage == "session_check" and _("Existing session check") or _("New session authentication")

    if success then
        self:rememberAdapterFeatures(details and details.features)
        self.last_connection_test_at = nowUtc()
        self.last_connection_test_result = "success"
        self.last_connection_error_category = nil
        self.last_connection_error_message_safe = nil
        local lines = {
            _("Connection Test"),
            _("Result: success"),
            T(_("Active server: %1"), self:getTargetDisplayLabel(active_source)),
            T(_("Duration: %1s"), tostring(elapsed_seconds)),
        }
        if details and details.handoff_trace then
            lines[#lines + 1] = details.main_http and _("Transport: Main LuaSocket") or _("Transport: Socket handoff")
        end
        if show_diagnostics then
            local features = details and details.features
            if features then
                lines[#lines+1]=features.shelfDeltaV1 and _("Delta Sync: available") or _("Delta Sync: full list")
                lines[#lines+1]=details.magic_available and _("Magic Shelf: read only") or _("Magic Shelf: unavailable")
                lines[#lines + 1] = features.shelfSnapshotV1 and _("Shelf snapshot: supported") or _("Shelf snapshot: legacy paging")
                lines[#lines + 1] = features.progressRevisionV1 and _("Progress revision: supported") or _("Progress revision: legacy checks")
            else
                lines[#lines + 1] = _("Adapter features unavailable. Using compatible defaults.")
            end
            lines[#lines + 1] = T(_("Step: %1"), stage_label)
            if details and details.request_elapsed_ms then
                lines[#lines + 1] = T(_("Request time: %1ms"), tostring(details.request_elapsed_ms))
            end
            lines[#lines + 1] = T(_("Tested URL: %1"), formatUrlForDisplay(tested_url, 64))
            lines[#lines + 1] = T(_("Route source: %1"), safeToString(active_source))
            lines[#lines + 1] = T(_("Switch reason: %1"), safeToString(route_reason))
        end
        if active_source == "remote" or active_source == "fallback" then
            lines[#lines + 1] = _("Using Remote URL.")
        end
        self:showConnectionReport(table.concat(lines, "\n"), details, 6,
            buildShareableConnectionReport(true, elapsed_seconds, active_source, code, details))
        return true
    end

    local diagnosed = self:diagnoseConnectionFailure(tested_url, response, code, current_ssid, active_source)
    if active_source == "local" and self.remote_url and self.remote_url ~= "" then
        local is_local_connectivity_issue = diagnosed.category == "timeout"
            or diagnosed.category == "connection_refused"
            or diagnosed.category == "host_unreachable"
            or diagnosed.category == "no_route_to_host"
            or diagnosed.category == "dns_failed"
        if is_local_connectivity_issue then
            rememberLocalConnectionFailure(self)
        end
    end
    self.last_connection_test_at = nowUtc()
    self.last_connection_test_result = "failed"
    self.last_connection_error_category = diagnosed.category
    self.last_connection_error_message_safe = diagnosed.safe_error

    if diagnosed.category == "no_wifi" then
        self:showConnectionReport(_("No network connection"), details, 3,
            buildShareableConnectionReport(false, elapsed_seconds, active_source, code, details, diagnosed.category))
        return false
    end

    local lines = {
        _("Connection Test"),
        _("Result: failed"),
        T(_("Active server: %1"), self:getTargetDisplayLabel(active_source)),
        T(_("Duration: %1s"), tostring(elapsed_seconds)),
    }
    if details and details.handoff_trace then
        lines[#lines + 1] = details.main_http and _("Transport: Main LuaSocket") or _("Transport: Socket handoff")
    end
    if show_diagnostics then
        lines[#lines + 1] = T(_("Step: %1"), stage_label)
        if code then lines[#lines + 1] = T(_("HTTP status: %1"), tostring(code)) end
        if details and details.adapter_health_ok ~= nil then
            local health_label = details.adapter_health_ok and _("reachable") or _("unexpected or missing response")
            lines[#lines + 1] = T(_("Adapter health endpoint: %1"), health_label)
            if details.adapter_health_elapsed_ms then
                lines[#lines + 1] = T(_("Health response time: %1ms"), tostring(details.adapter_health_elapsed_ms))
            end
            if details.adapter_health_error then
                lines[#lines + 1] = T(_("Health check error: %1"), details.adapter_health_error)
            end
        end
        if details and details.direct_tcp_available ~= nil then
            local tcp_label = details.direct_tcp_available and _("reachable") or _("unreachable")
            lines[#lines + 1] = T(_("Direct TCP to Adapter: %1"), tcp_label)
            if details.direct_tcp_elapsed_ms then
                lines[#lines + 1] = T(_("TCP response time: %1ms"), tostring(details.direct_tcp_elapsed_ms))
            end
            if details.direct_tcp_error then
                lines[#lines + 1] = T(_("TCP error: %1"), details.direct_tcp_error)
            end
            local proxy_label = details.http_proxy_configured and _("enabled") or _("disabled")
            lines[#lines + 1] = T(_("KOReader HTTP proxy: %1"), proxy_label)
        end
        if details and details.request_elapsed_ms then
            lines[#lines + 1] = T(_("Request time: %1ms"), tostring(details.request_elapsed_ms))
        end
        lines[#lines + 1] = T(_("Tested URL: %1"), formatUrlForDisplay(tested_url, 64))
        lines[#lines + 1] = T(_("Route source: %1"), safeToString(active_source))
        lines[#lines + 1] = T(_("Failure reason: %1"), diagnosed.category)
        lines[#lines + 1] = T(_("Details: %1"), diagnosed.safe_error)
        lines[#lines + 1] = T(_("Next suggestion: %1"), diagnosed.suggestion)
    else
        lines[#lines + 1] = T(_("Failure reason: %1"), diagnosed.category)
        if diagnosed.safe_error ~= "" then
            lines[#lines + 1] = T(_("Details: %1"), diagnosed.safe_error)
        end
    end
    self:showConnectionReport(table.concat(lines, "\n"), details, 8,
        buildShareableConnectionReport(false, elapsed_seconds, active_source, code, details, diagnosed.category))
    return false
end

-- ---------------------------------------------------------------------------
-- Dedicated menu-bar tab injection
-- ---------------------------------------------------------------------------
end

return M
