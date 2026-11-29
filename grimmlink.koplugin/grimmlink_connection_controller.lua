local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local ConfirmBox = deps.ConfirmBox
    local InfoMessage = deps.InfoMessage
    local NetworkMgr = deps.NetworkMgr
    local UIManager = deps.UIManager
    local Device = deps.Device
    local ReaderHttp = deps.ReaderHttp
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

function Grimmlink:resolveServerUrl(force_refresh)
    local _force_refresh = force_refresh
    if _force_refresh then
        -- Keep parameter for explicit caller intent; resolution is currently always refreshed.
    end
    local local_url = normalizeConnectionUrl(self.server_url)
    local remote_url = normalizeConnectionUrl(self.remote_url)
    local current_ssid = self:getCurrentSSID()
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

    if local_url == "" and remote_url ~= "" then
        selected_url = remote_url
        selected_source = "remote"
        reason = "local_url_missing"
    elseif remote_url == "" then
        selected_url = local_url
        selected_source = local_url ~= "" and "local" or "unknown"
        reason = "remote_url_missing"
    elseif remote_url ~= "" and (recent_local_failure or fallback_until > now_ts) then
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

function Grimmlink:refreshApiClient(force_refresh)
    if self:isApiReady() then
        local primary = self:resolveServerUrl(force_refresh)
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
        if self.remote_url ~= "" and self.server_url ~= "" and type(self.api.setFallbackUrl) == "function" then
            -- Avoid remote->local fallback because it doubles blocking timeout and
            -- can freeze UI when remote is down.
            if self.active_url_source == "local" then
                self.api:setFallbackUrl(normalizeConnectionUrl(self.remote_url))
            else
                self.api:setFallbackUrl(nil)
            end
        end
        return true
    end
    return false
end

function Grimmlink:configureServerUrl()
    local current_value = safeToString(self.server_url)
    if current_value == "" then
        current_value = "http://"
    end
    self:showTextInput(_("Local URL (home network)"), current_value, "http://192.168.1.100:6060", false, function(value)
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
    self:showTextInput(_("Local URL (home network)"), pending_local, "http://192.168.1.100:6060", false, function(server_url)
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

function Grimmlink:getReaderHttpTransport(api)
    if not Device or type(Device.isAndroid) ~= "function" or not Device:isAndroid()
        or not UIManager or type(UIManager.scheduleIn) ~= "function" then return end
    if ReaderHttp and ReaderHttp.supports(api.server_url)
        and (not api.fallback_url or ReaderHttp.supports(api.fallback_url)) then return ReaderHttp end
end

function Grimmlink:runAdapterRequest(request, on_done, trap_widget, disable_fallback)
    local api = self.api
    local worker_api = setmetatable({}, getmetatable(api))
    for key, value in pairs(api) do
        worker_api[key] = value
    end
    if disable_fallback then
        worker_api.fallback_url = nil
    end
    local server_url, remote_url = self.server_url, self.remote_url
    local username, password = self.username, self.password
    local original_token = api.session_token
    local transport = self:getReaderHttpTransport(worker_api)
    local function execute()
        local success, response, code, details = request(worker_api)
        if not success then response = safeToString(response) end
        if transport and type(details) == "table" then details.reader_transport = true end
        return {
            success = success, response = response, code = code, details = details,
            session_token = worker_api.session_token, session_expires_at = worker_api.session_expires_at,
            session_cleared = original_token ~= nil and worker_api.session_token == nil,
        }
    end
    local function finish(completed, result)
        if not completed or self.api ~= api or self.server_url ~= server_url or self.remote_url ~= remote_url
            or self.username ~= username or self.password ~= password or api.server_url ~= worker_api.server_url then
            return on_done(nil)
        end
        if not result then
            return on_done(false, _("Background Adapter request returned no result"))
        end
        if api.session_token == original_token and not (result.details and result.details.used_fallback)
            and (result.success or result.session_cleared) then
            api.session_token = result.session_token
            api.session_expires_at = result.session_expires_at
        end
        return on_done(result.success, result.response, result.code, result.details)
    end
    if not transport then return self:runAdapterTask(execute, finish, trap_widget) end

    local cancelled = false
    if trap_widget then trap_widget.dismiss_callback = function() cancelled = true end end
    worker_api.reader_http = function(req, timeout)
        return transport.request(req, timeout, function() return cancelled end)
    end
    local thread = coroutine.create(execute)
    local function step()
        local ok, result = coroutine.resume(thread)
        if ok and coroutine.status(thread) ~= "dead" then
            UIManager:scheduleIn(0.025, step)
            return
        end
        if trap_widget then trap_widget.dismiss_callback = nil end
        return finish(not cancelled, ok and result or nil)
    end
    self:runAfterUiSettles(step)
    return true
end

function Grimmlink:testConnection(diagnostics_mode)
    local show_diagnostics = diagnostics_mode == true
    if not self:requireReady({ require_api = true }) then
        return false
    end

    if not self:isOnline() then
        self:showMessage(_("No network connection"), 3)
        return false
    end

    if not self:refreshApiClient(true) then
        self:showMessage(_("Connection failed:\nAPI client not available"), 4)
        return false
    end

    local tested_url = safeToString(self.active_url or self.server_url):gsub("/$", "")
    local current_ssid = self.last_resolved_ssid or self:getCurrentSSID()
    local active_source = self.active_url_source or "unknown"
    if self._connection_test_running then return false end
    self._connection_test_running = true
    local route_reason = self.last_url_switch_reason
    local loading_widget = InfoMessage:new{
        text = _("Testing connection..."),
        timeout = 120,
    }
    UIManager:show(loading_widget)
    local started_at = nowUtc()
    return self:runAdapterRequest(function(api)
        return api:checkConnection(30, 12)
    end, function(success, response, code, details)
        self._connection_test_running = false
        loading_widget.dismiss_callback = nil
        UIManager:close(loading_widget)
        if success == nil then return false end
        return self:reportConnectionTest(show_diagnostics, tested_url, current_ssid, active_source,
            route_reason, started_at, success, response, code, details)
    end, loading_widget, true)
end

function Grimmlink:reportConnectionTest(show_diagnostics, tested_url, current_ssid, active_source,
        route_reason, started_at, success, response, code, details)
    local elapsed_seconds = math.max(0, nowUtc() - started_at)
    local stage = details and details.connection_stage
    local stage_label = stage == "session_check" and _("Existing session check") or _("New session authentication")

    if success then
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
        if show_diagnostics then
            lines[#lines + 1] = T(_("Step: %1"), stage_label)
            if details and details.reader_transport then
                lines[#lines + 1] = _("Transport: Android native HTTP")
            end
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
        self:showMessage(table.concat(lines, "\n"), 6)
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
            local cooldown_seconds = tonumber(self.local_fail_cooldown_seconds) or 60
            self._local_fail_cooldown_until = nowUtc() + cooldown_seconds
        end
    end
    self.last_connection_test_at = nowUtc()
    self.last_connection_test_result = "failed"
    self.last_connection_error_category = diagnosed.category
    self.last_connection_error_message_safe = diagnosed.safe_error

    if diagnosed.category == "no_wifi" then
        self:showMessage(_("No network connection"), 3)
        return false
    end

    local lines = {
        _("Connection Test"),
        _("Result: failed"),
        T(_("Active server: %1"), self:getTargetDisplayLabel(active_source)),
        T(_("Duration: %1s"), tostring(elapsed_seconds)),
    }
    if show_diagnostics then
        lines[#lines + 1] = T(_("Step: %1"), stage_label)
        if details and details.reader_transport then lines[#lines + 1] = _("Transport: Android native HTTP") end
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
    self:showMessage(table.concat(lines, "\n"), 8)
    return false
end

-- ---------------------------------------------------------------------------
-- Dedicated menu-bar tab injection
-- ---------------------------------------------------------------------------
end

return M
