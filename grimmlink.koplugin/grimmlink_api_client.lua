local Route = require("grimmlink_route")
local ShelfDelta = require("grimmlink_shelf_delta")
local http = require("socket.http")
local https = require("ssl.https")
local _ok_socket, socket = pcall(require, "socket")
local ltn12 = require("ltn12")
local json = require("json")
local logger = require("logger")
local _ok_lfs, lfs = pcall(require, "lfs")
if not _ok_lfs then lfs = nil end
local _ok_data_storage, DataStorage = pcall(require, "datastorage")
if not _ok_data_storage then DataStorage = nil end
local _ok_ffi, ffi = pcall(require, "ffi")
if not _ok_ffi then ffi = nil end
if ffi then pcall(ffi.cdef, "int system(const char *command);") end

local unpack_values = table.unpack or unpack
local async_request_sequence = 0

local APIClient = {
    timeout = 25,
    secure_logs = false,
    debug_logging = false,
    api_prefix = "/api/grimmlink/v2",
}

local function redact_urls(message)
    if type(message) ~= "string" then
        return tostring(message)
    end
    return message:gsub("https?://[^%s]+", "[URL REDACTED]")
end

local function md5(value)
    local ok, sha2 = pcall(require, "ffi/sha2")
    if ok and sha2 and type(sha2.md5) == "function" then
        return sha2.md5(value or "")
    end
    return nil
end

local function normalizeNumericId(value)
    local num = tonumber(value)
    if num then
        return tostring(math.floor(num))
    end
    local raw = tostring(value or "")
    local digits = raw:match("^%-?%d+")
    if digits then
        return digits
    end
    return raw
end

function APIClient:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function APIClient:init(server_url, username, password, debug_logging)
    local old_url, old_user, old_password = self.server_url, self.username, self.password
    self.server_url = tostring(server_url or "")
    self.fallback_url = nil
    self.username = tostring(username or "")
    self.password = tostring(password or "")
    self.debug_logging = debug_logging == true
    self.secure_logs = debug_logging == true

    if self.server_url:sub(-1) == "/" then
        self.server_url = self.server_url:sub(1, -2)
    end
    if old_url ~= self.server_url or old_user ~= self.username or old_password ~= self.password then
        self.device_token=nil
        self.session_context_revision = (self.session_context_revision or 0) + 1
        self._last_auth_attempt = nil
        self.session_token = nil
        self.session_expires_at = nil
    end
end

function APIClient:setFallbackUrl(url)
    if url and url ~= "" then
        self.fallback_url = tostring(url):gsub("/$", "")
    else
        self.fallback_url = nil
    end
end

function APIClient:getLastPrimaryFailure()
    return self._last_primary_failure
end

function APIClient:_resolveAuthKey()
    if self.password == "" then
        return ""
    end
    return md5(self.password)
end

function APIClient:log(level, ...)
    local args = { ... }
    if self.secure_logs then
        for i = 1, #args do
            args[i] = redact_urls(args[i])
        end
    end

    if level == "warn" then
        logger.warn(unpack_values(args))
    elseif level == "err" then
        logger.err(unpack_values(args))
    elseif level == "dbg" then
        if self.debug_logging then logger.dbg(unpack_values(args)) end
    else
        logger.info(unpack_values(args))
    end
end

function APIClient:_urlEncode(value)
    if value == nil then
        return ""
    end
    local encoded = tostring(value)
    encoded = encoded:gsub("\n", "\r\n")
    encoded = encoded:gsub("([^%w %-%_%.~])", function(char)
        return string.format("%%%02X", string.byte(char))
    end)
    encoded = encoded:gsub(" ", "+")
    return encoded
end

function APIClient:_apiPath(path)
    return self.api_prefix .. tostring(path or "")
end

function APIClient:parseJSON(response_text)
    if not response_text or response_text == "" then
        return nil, "Empty response"
    end

    local ok, decoded = pcall(json.decode, response_text)
    if not ok then
        return nil, "Invalid JSON response"
    end

    return decoded, nil
end

function APIClient:extractErrorMessage(response_text, code)
    local decoded = nil
    if response_text and response_text ~= "" then
        decoded = select(1, self:parseJSON(response_text))
    end

    if decoded then
        if decoded.message then
            return decoded.message
        end
        if decoded.error then
            if type(decoded.error) == "string" then
                return decoded.error
            end
            if type(decoded.error) == "table" and decoded.error.message then
                return decoded.error.message
            end
        end
        if decoded.detail then
            return decoded.detail
        end
    end

    if response_text and response_text ~= "" and #response_text < 300 then
        return response_text
    end

    local fallback = {
        [400] = "Bad Request",
        [401] = "Unauthorized - Invalid credentials",
        [403] = "Forbidden - Access denied",
        [404] = "Not Found",
        [409] = "Conflict",
        [415] = "Unsupported Media Type",
        [422] = "Unprocessable Entity",
        [500] = "Internal Server Error",
        [503] = "Service Unavailable",
    }
    return fallback[code] or ("HTTP " .. tostring(code))
end

local function cloneHeaders(headers)
    local copied = {}
    for key, value in pairs(headers or {}) do
        copied[key] = value
    end
    return copied
end

local function summarizeUrlForLogs(url)
    local text = tostring(url or "")
    local protocol, host = text:match("^(https?://)([^/%?]+)")
    if protocol and host then
        return protocol .. host
    end
    return text:gsub("%?.*$", "")
end

local function performHttp(client, protocol, request, timeout)
    if client.request_transport then return client.request_transport(request, timeout) end
    protocol.TIMEOUT = timeout
    return protocol.request(request)
end

function APIClient:_performRequest(base_url, method, path, body, extra_headers, timeout_sec, without_auth)
    local request_started = _ok_socket and socket.gettime and socket.gettime() or os.time()
    local function elapsedMilliseconds()
        local now = _ok_socket and socket.gettime and socket.gettime() or os.time()
        return math.max(0, math.floor((now - request_started) * 1000 + 0.5))
    end
    if self.reader_route and not without_auth then
        base_url=Route.choose(self)
        if not base_url then
            return {success=false,transport_error=true,response="No verified Adapter route",elapsed_ms=elapsedMilliseconds()}
        end
    end
    local url = tostring(base_url or "") .. tostring(path or "")
    self:log("info", "GrimmLink API:", method, summarizeUrlForLogs(url))

    local protocol = url:match("^https://") and https or http

    local headers = cloneHeaders(extra_headers)
    headers["Accept"] = headers["Accept"] or "application/json"

    if not without_auth and method == "POST" and path == self:_apiPath("/auth/session")
        and self.username ~= "" and self.password ~= "" then
        headers["x-auth-user"] = self.username
        headers["x-auth-key"] = self:_resolveAuthKey()
    elseif not without_auth and self.session_token then
        headers["Authorization"] = "Bearer " .. self.session_token
    end

    local request_body = nil
    local source = nil
    if body ~= nil then
        if type(body) == "table" then
            request_body = json.encode(body)
            headers["Content-Type"] = "application/json"
        else
            request_body = tostring(body)
        end
        headers["Content-Length"] = tostring(#request_body)
        source = ltn12.source.string(request_body)
    end

    local response_buffer = {}
    local ok, code, response_headers = performHttp(self, protocol, {
        url = url,
        method = method,
        headers = headers,
        redirect = false,
        source = source,
        sink = ltn12.sink.table(response_buffer),
    }, timeout_sec or self.timeout)

    if type(code) ~= "number" then
        if not without_auth then self.route_result=nil end
        local error_message = tostring(code or ok or "connection failed")
        self:log("warn", "GrimmLink API request failed:", error_message)
        return {
            success = false,
            code = nil,
            response = error_message,
            headers = response_headers,
            transport_error = true,
            url = url,
            elapsed_ms = elapsedMilliseconds(),
        }
    end

    local response_text = table.concat(response_buffer)
    local parsed = nil
    if response_text ~= "" then
        parsed = select(1, self:parseJSON(response_text))
    end

    if code >= 200 and code < 300 then
        return {
            success = true,
            code = code,
            response = parsed or response_text,
            headers = response_headers,
            transport_error = false,
            url = url,
            elapsed_ms = elapsedMilliseconds(),
        }
    end

    local error_message = self:extractErrorMessage(response_text, code)
    self:log("warn", "GrimmLink API HTTP", code, error_message)
    return {
        success = false,
        code = code,
        response = error_message,
        headers = response_headers,
        transport_error = false,
        url = url,
        elapsed_ms = elapsedMilliseconds(),
    }
end

local function parseUtcTimestamp(value)
    if type(value) ~= "string" then return tonumber(value) end
    local y, m, d, h, min, sec = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
    if not y then return nil end
    local ok, local_time = pcall(os.time, { year = tonumber(y), month = tonumber(m), day = tonumber(d),
        hour = tonumber(h), min = tonumber(min), sec = tonumber(sec), isdst = false })
    -- Some Windows Lua builds cannot represent local times near the Unix epoch.
    if not ok or not local_time then return nil end
    local offset = os.difftime(os.time(), os.time(os.date("!*t")))
    return local_time + offset
end

function APIClient:hasActiveSession()
    return type(self.session_token) == "string" and self.session_token ~= ""
        and (not self.session_expires_at or os.time() < self.session_expires_at - 60)
end

local function adapterSessionRejected(result)
    return result.code == 401 and (result.response == "Adapter session is invalid or expired."
        or result.response == "Adapter bearer token required.")
end

function APIClient:request(method, path, body, extra_headers, timeout_sec)
    if not self.server_url or self.server_url == "" then
        return false, nil, "Server URL not configured", nil, {
            category = "url_missing",
            used_url = "",
            used_fallback = false,
            fallback_attempted = false,
            fallback_success = false,
        }
    end

    local session_path = self:_apiPath("/auth/session")
    if path ~= session_path and not self:hasActiveSession() then
        local authenticated, message, auth_code = self:testAuth(timeout_sec)
        if not authenticated then
            return false, auth_code, message
        end
    end

    local cached_route=self.reader_route and self.route_result and self.route_result.at
        and os.time()-self.route_result.at<60
    local primary = self:_performRequest(self.server_url, method, path, body, extra_headers, timeout_sec)
    -- Only replay a read, or a comparison that is safe to repeat, after a stale route fails.
    if cached_route and primary.transport_error and not self.route_retry
        and (method=="GET" or path==self:_apiPath("/device/inventory")) then
        self.route_result=nil
        primary=self:_performRequest(self.server_url,method,path,body,extra_headers,timeout_sec)
    end
    if not self.device_token and path ~= session_path and adapterSessionRejected(primary) then
        self.session_token = nil
        self.session_expires_at = nil
        local authenticated, message, auth_code = self:testAuth(timeout_sec)
        if not authenticated then
            return false, auth_code, message
        end
        primary = self:_performRequest(self.server_url, method, path, body, extra_headers, timeout_sec)
    end
    local now_ts = os.time()
    local details = {
        primary_url = self.server_url .. path,
        used_url = primary.url,
        used_fallback = false,
        fallback_attempted = false,
        fallback_success = false,
        elapsed_ms = primary.elapsed_ms,
        transport_error = primary.transport_error,
    }

    if primary.transport_error and self.fallback_url and self.fallback_url ~= "" and self.fallback_url ~= self.server_url then
        self._last_primary_failure = {
            url = self.server_url,
            at = now_ts,
            error = primary.response,
        }
        details.fallback_attempted = true
        self:log("info", "GrimmLink API: primary failed, trying fallback:", summarizeUrlForLogs(self.fallback_url))
        local fallback_timeout = self.fallback_timeout
        if fallback_timeout == nil then
            fallback_timeout = timeout_sec or self.timeout
        end
        local fallback = self:_performRequest(self.fallback_url, method, path, body, extra_headers, fallback_timeout)
        details.used_url = fallback.url
        details.used_fallback = true
        details.transport_error = fallback.transport_error
        details.fallback_success = not fallback.transport_error
        details.fallback_http_code = fallback.code
        details.fallback_error = fallback.response
        if fallback.success then
            self:log("info", "GrimmLink API: remote fallback succeeded")
        elseif fallback.transport_error then
            self:log("warn", "GrimmLink API: remote fallback failed")
        end
        return fallback.success, fallback.code, fallback.response, fallback.headers, details
    end

    if primary.success and type(self._last_primary_failure) == "table"
        and tostring(self._last_primary_failure.url or "") == tostring(self.server_url) then
        self._last_primary_failure = nil
    end

    return primary.success, primary.code, primary.response, primary.headers, details
end

function APIClient:testAuth(timeout_sec)
    if self.username == "" then
        return false, "Username not configured"
    end
    if self.password == "" then
        return false, "Password not configured"
    end
    if not self:_resolveAuthKey() then
        return false, "MD5 support is unavailable on this KOReader installation"
    end

    local success, code, response, _headers, details = self:request(
        "POST",
        self:_apiPath("/auth/session"),
        nil,
        nil,
        timeout_sec
    )
    if success and type(response) == "table" and type(response.accessToken) == "string" and response.accessToken ~= "" then
        self.session_token = response.accessToken
        self.session_expires_at = parseUtcTimestamp(response.expiresAt)
        return true, response, code, details
    end
    if success then
        return false, "Adapter session response has no access token", code, details
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code, details
end

function APIClient:_probeDirectTcp(timeout_sec)
    if not _ok_socket or type(socket.tcp) ~= "function" then
        return { available = false, error = "LuaSocket TCP is unavailable" }
    end
    local host, port = self.server_url:match("^https?://([^/:]+):(%d+)")
    if not host then host = self.server_url:match("^https?://([^/:]+)") end
    if not host then return { available = false, error = "Invalid Adapter URL" } end
    port = tonumber(port) or (self.server_url:match("^https://") and 443 or 80)
    local tcp = socket.tcp()
    if not tcp then return { available = false, error = "Cannot create LuaSocket TCP connection" } end
    pcall(tcp.settimeout, tcp, timeout_sec or 2)
    local started = _ok_socket and socket.gettime and socket.gettime() or os.time()
    local connected, err = tcp:connect(host, port)
    local ended = _ok_socket and socket.gettime and socket.gettime() or os.time()
    pcall(tcp.close, tcp)
    return {
        available = connected == 1 or connected == true,
        elapsed_ms = math.max(0, math.floor((ended - started) * 1000 + 0.5)),
        error = connected and nil or tostring(err or "TCP connection failed"),
    }
end

function APIClient:checkConnection(auth_timeout, probe_timeout, defer_transport_diagnostics)
    if self.reader_route then
        local url,status,code=Route.choose(self,true)
        return url~=nil,status,code,{connection_stage="direct",transport_error=not url,
            route=self.route_result and self.route_result.source,
            request_elapsed_ms=self.route_result and self.route_result.ms}
    end
    if self.device_token then
        -- One authenticated local read. No health, capabilities or shelf probes.
        local r=self:_performRequest(self.server_url,"GET",self:_apiPath("/device/connect"),nil,nil,5)
        local ok=r.success and type(r.response)=="table" and r.response.connected==true
            and type(r.response.features)=="table"
        return ok,r.response,r.code,{connection_stage="direct",transport_error=r.transport_error,
            request_elapsed_ms=r.elapsed_ms}
    end
    local function connectionFailure(message, code, details, request_elapsed_ms)
        details.request_elapsed_ms = request_elapsed_ms
        if not code and not (defer_transport_diagnostics and details.transport_error) then
            local health = self:_performRequest(self.server_url, "GET", "/healthcheck", nil, nil, 2, true)
            details.adapter_health_code = health.code
            details.adapter_health_ok = health.success and type(health.response) == "table" and health.response.status == "ok"
            details.adapter_health_elapsed_ms = health.elapsed_ms
            details.adapter_health_error = health.transport_error and tostring(health.response) or nil
            details.http_proxy_configured = http.PROXY ~= nil and http.PROXY ~= ""
            local tcp = self.request_transport and {} or self:_probeDirectTcp(2)
            details.direct_tcp_available = tcp.available
            details.direct_tcp_elapsed_ms = tcp.elapsed_ms
            details.direct_tcp_error = tcp.error
        end
        return false, message, code, details
    end

    if self:hasActiveSession() then
        -- Adapter V2 protects this small, read-only response with its Reader credentials dependency.
        local probe = self:_performRequest(self.server_url, "GET", self:_apiPath("/books/read-statuses"), nil, nil, probe_timeout)
        local details = {
            connection_stage = "session_check", request_elapsed_ms = probe.elapsed_ms,
            transport_error = probe.transport_error,
        }
        if probe.success then
            local response = probe.response
            if type(response) == "table" and type(response.statuses) == "table" and #response.statuses > 0 then
                return true, nil, probe.code, details
            end
            return false, "Invalid Adapter read-status response", probe.code, details
        end
        if not adapterSessionRejected(probe) then
            return connectionFailure(probe.response, probe.code, details, probe.elapsed_ms)
        end
        self.session_token = nil
        self.session_expires_at = nil
    end

    local ok, response, code, details = self:testAuth(auth_timeout)
    details = details or {}
    details.connection_stage = "session_create"
    details.request_elapsed_ms = details.request_elapsed_ms or details.elapsed_ms
    if ok then return true, nil, code, details end
    return connectionFailure(response, code, details, details.request_elapsed_ms)
end

function APIClient:getBookByHash(book_hash)
    local success, code, response = self:request(
        "GET",
        self:_apiPath("/books/resolve?hash=" .. self:_urlEncode(book_hash))
    )
    if success and type(response) == "table" then
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

local function progressOperationId(payload)
    if payload.operationId then return payload.operationId end
    local ok, sha2 = pcall(require, "ffi/sha2")
    if not ok or type(sha2.md5) ~= "function" then return nil end
    local seed = table.concat({ tostring(payload.bookHash or payload.document or ""),
        tostring(payload.timestamp or ""), tostring(payload.progress or payload.location or ""),
        tostring(payload.deviceId or "") }, "|")
    local digest = tostring(sha2.md5(seed) or ""):lower()
    if not digest:match("^[0-9a-f]+$") or #digest ~= 32 then return nil end
    return table.concat({ digest:sub(1, 8), digest:sub(9, 12), digest:sub(13, 16),
        digest:sub(17, 20), digest:sub(21, 32) }, "-")
end

function APIClient:normalizeProgressResponse(book_hash, response, code)
    if type(response) ~= "table" then
        return false, response or "Invalid progress response", code
    end

    -- Adapter V2 returns a position object.  Accept the legacy KOReader shape
    -- as well because an Adapter may be upgraded independently from its
    -- installed reader plugin during the V2 rollout.
    local payload = type(response.data) == "table" and response.data or response
    local position = type(payload.position) == "table" and payload.position or nil
    local format = tostring(
        (position and position.format) or payload.fileFormat or payload.format or ""
    ):upper()
    local page = tonumber((position and position.page) or payload.currentPage or payload.page)
    local location
    if position then
        location = format == "EPUB" and (position.xpointer or position.cfi) or (page and tostring(page) or nil)
    else
        location = payload.location or payload.progress or payload.xpointer or payload.cfi
        if not location and page then
            location = tostring(page)
        end
    end
    if not location then
        return false, "Adapter returned no KOReader position", code
    end
    local percentage
    if position then
        percentage = (tonumber(payload.fraction) or 0) * 100
    else
        percentage = tonumber(payload.percentage)
        if percentage == nil and payload.fraction ~= nil then
            percentage = (tonumber(payload.fraction) or 0) * 100
        end
    end
    return true, {
        bookHash = book_hash, document = book_hash,
        fileFormat = format, bookType = format,
        progress = location, location = location,
        percentage = percentage or 0,
        percentageIsPercent = true,
        currentPage = page,
        totalPages = tonumber((position and position.totalPages) or payload.totalPages),
        timestamp = tonumber(payload.timestamp)
            or (payload.source == "book-api" and tonumber(payload.bookUpdatedAt))
            or parseUtcTimestamp(payload.updatedAt),
        revision = type(payload.revision) == "string" and payload.revision or nil,
        bookUpdatedAt = tonumber(payload.bookUpdatedAt),
        device = type(payload.device) == "string" and payload.device or nil,
        deviceId = type(payload.deviceId) == "string" and payload.deviceId or nil,
        updatedAt = payload.updatedAt, source = payload.source or payload.device,
    }, code
end

function APIClient:getProgressHistory(book_hash)
    local ok, code, body = self:request("GET", self:_apiPath("/progress/" .. self:_urlEncode(book_hash) .. "/history"))
    if not ok then return false, body, code end
    if type(body) ~= "table" or body.bookHash ~= book_hash or type(body.items) ~= "table" then
        return false, "Invalid progress history", code
    end
    local items = {}
    for i=1, math.min(#body.items, 25) do
        local item = body.items[i]
        local pos = type(item) == "table" and item.position
        local format = type(pos) == "table" and tostring(pos.format):upper()
        local fixed = format == "PDF" or format == "CBX" or format == "DJVU" or format == "CBZ" or format == "CBR"
        local page = fixed and tonumber(pos.page)
        local native = format == "EPUB" and type(pos.xpointer) == "string" and pos.xpointer:match("^/")
        if native or (page and page >= 1 and page % 1 == 0) then
            -- Historical CFIs alone cannot be applied as KOReader XPointer locations.
            local valid, row = self:normalizeProgressResponse(book_hash, item, code)
            if valid then
                items[#items+1] = row
            end
        end
    end
    return true, items, code
end

function APIClient:getProgress(book_hash, timeout_sec)
    local success, code, response = self:request(
        "GET",
        self:_apiPath("/progress/" .. self:_urlEncode(book_hash) .. "?reader=koreader"),
        nil,
        nil,
        timeout_sec
    )
    if success then
        return self:normalizeProgressResponse(book_hash, response, code)
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:updateProgress(progress_payload)
    local book_hash = progress_payload.bookHash or progress_payload.document
    local format = tostring(progress_payload.fileFormat or progress_payload.bookType or ""):upper()
    if format == "CBX" then format = "CBZ" end
    local operation_id = progressOperationId(progress_payload)
    if not book_hash or not operation_id or format == "" then
        return false, "Book hash, format, and stable operation ID are required", 422
    end
    local fixed = format == "PDF" or format == "CBZ" or format == "CBR" or format == "DJVU"
    local location = progress_payload.location or progress_payload.progress
    local page = fixed and tonumber(progress_payload.currentPage or location) or nil
    if fixed and (not page or page < 1) then
        return false, "A valid page is required for this format", 422
    end
    if not fixed and (not location or tostring(location) == "") then
        return false, "An XPointer is required for EPUB progress", 422
    end
    local payload = {
        operationId = operation_id,
        expectedRevision = progress_payload.expectedRevision,
        expectedUpdatedAt = progress_payload.expectedUpdatedAt,
        source = "koreader",
        device = { id = progress_payload.deviceId or "koreader", name = progress_payload.device or "KOReader" },
        updatedAt = os.date("!%Y-%m-%dT%H:%M:%SZ", tonumber(progress_payload.timestamp) or os.time()),
        fraction = math.max(0, math.min(1, (tonumber(progress_payload.percentage) or 0) / 100)),
        position = { format = format, xpointer = not fixed and tostring(location) or nil,
            page = page, totalPages = fixed and tonumber(progress_payload.totalPages) or nil },
    }
    local path=self.device_token and not progress_payload.reviewed and "/device/uploads/progress/" or "/progress/"
    local success, code, response = require("grimmlink_delivery").send(self,"PUT",
        self:_apiPath(path .. self:_urlEncode(book_hash)),payload,self.device_token and not progress_payload.reviewed)
    if success and code==202 and type(response)=="table" and response.status=="queued" then
        return false,response,code
    end
    if type(response) == "table" and (response.conflictDetected == true or response.status == "conflict") then
        return false, response, code
    end
    if self.device_token and success and type(response)=="table" and type(response.readestProjection)=="table"
        and response.readestProjection.status=="synced" then return true,response,code end
    if success and type(response) == "table" and type(response.nativeSync) == "table"
        and response.nativeSync.status == "synced" then
        return true, response, code
    end
    if success then return false, "Native KOReader position was not synced", code end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:submitSession(session_payload)
    local success, code, response = self:request("POST", self:_apiPath("/reading-sessions"), session_payload)
    if success then
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:submitSessionBatch(book_id, book_hash, book_type, device, device_id, sessions)
    local payload = {
        bookId = tonumber(book_id) or book_id,
        bookHash = book_hash,
        bookType = book_type or "EPUB",
        device = device,
        deviceId = device_id,
        sessions = sessions,
    }

    local success, code, response = self:request("POST", self:_apiPath("/reading-sessions/batch"), payload)
    if success then
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

local function readPrefix(path, max_bytes)
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local data = fh:read(max_bytes or 512)
    fh:close()
    return data
end

local function readTail(path, max_bytes)
    local fh = io.open(path, "rb")
    if not fh then
        return nil
    end
    local size = fh:seek("end")
    if not size then
        fh:close()
        return nil
    end
    local window = tonumber(max_bytes) or 4096
    if window < 256 then
        window = 256
    end
    local start = size - window
    if start < 0 then
        start = 0
    end
    fh:seek("set", start)
    local data = fh:read("*a")
    fh:close()
    return data
end

local function looksLikeTextErrorPayload(prefix)
    local sample = tostring(prefix or ""):lower()
    if sample == "" then
        return false
    end
    if sample:find("<!doctype html", 1, true) then return true end
    if sample:find("<html", 1, true) then return true end
    if sample:find("{\"timestamp\":", 1, true) then return true end
    if sample:find("\"status\":", 1, true) and sample:find("\"error\":", 1, true) then return true end
    return false
end

local function canonicalFormatToken(value)
    local raw = tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if raw == "" then
        return nil
    end

    raw = raw:lower():gsub("^%.", ""):gsub("[?#].*$", "")
    local slash_value = raw:match("/([%w%+%-%.]+)$")
    if slash_value and slash_value ~= "" then
        raw = slash_value
    end

    if raw == "epub+zip" or raw == "x-epub+zip" then return "epub" end
    if raw == "x-pdf" then return "pdf" end
    if raw == "octet-stream" or raw == "binary" then return nil end
    return raw ~= "" and raw or nil
end

local function isZipLikeExpectedFormat(fmt)
    local value = canonicalFormatToken(fmt)
    return value == "epub" or value == "cbz" or value == "zip"
end

local function isPdfExpectedFormat(fmt)
    local value = canonicalFormatToken(fmt)
    return value == "pdf"
end

local function hasPrefix(data, signature)
    if type(data) ~= "string" or type(signature) ~= "string" then
        return false
    end
    return data:sub(1, #signature) == signature
end

local function normalizeBookFormat(value)
    local token = canonicalFormatToken(value)
    if not token then
        return nil
    end
    return token:upper()
end

local function extractExtension(value)
    local raw = tostring(value or ""):gsub("[?#].*$", "")
    if raw == "" then
        return nil
    end
    local ext = raw:match("%.([%w%+%-]+)$") or raw:match("^([%w%+%-]+)$")
    if not ext or ext == "" then
        return nil
    end
    return canonicalFormatToken(ext)
end

local function inferExpectedFormat(expected_format, dest_path)
    local normalized = canonicalFormatToken(expected_format)
    if normalized then
        return normalized
    end
    local inferred = extractExtension(dest_path)
    if inferred then
        return inferred
    end
    return nil
end

local function hasPdfEofMarker(path)
    local tail = readTail(path, 8192)
    if type(tail) ~= "string" or tail == "" then
        return false
    end
    return tail:find("%%EOF", 1, true) ~= nil
end

local function normalizeShelfType(value)
    local shelf_type = tostring(value or "regular"):lower()
    if shelf_type ~= "magic" then
        return "regular"
    end
    return shelf_type
end

local function normalizeMetadataCursor(value)
    if type(value) ~= "string" then
        return nil
    end
    local text = value:match("^%s*(.-)%s*$")
    if text == "" then
        return nil
    end
    if text:match("^function:") then
        return nil
    end
    if text:match("^m1%.[A-Za-z0-9_%-]+$") then return text end
    if text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d+Z$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d+[+-]%d%d:%d%d$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$") then
        return text
    end
    return nil
end

function APIClient:buildMetadataBatchPayload(book_id, book_hash, book_file_id, file_format, device, device_id, rating, annotations, bookmarks, pull_since, pull_limit)
    local normalized_annotations = nil
    if type(annotations) == "table" and #annotations > 0 then
        normalized_annotations = annotations
    end

    local normalized_bookmarks = nil
    if type(bookmarks) == "table" and #bookmarks > 0 then
        normalized_bookmarks = bookmarks
    end

    local normalized_cursor = normalizeMetadataCursor(pull_since)

    return {
        schemaVersion = 1,
        syncMode = "incremental",
        bookId = tonumber(book_id) or book_id,
        bookHash = book_hash,
        bookFileId = tonumber(book_file_id) or book_file_id,
        fileFormat = file_format or "EPUB",
        device = device,
        deviceId = device_id,
        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        -- Adapter accepts timestamp and opaque m1 pagination cursors.
        -- Null sentinels and legacy function values are omitted.
        since = normalized_cursor,
        cursor = normalized_cursor,
        limit = pull_limit,
        rating = rating,
        annotations = normalized_annotations,
        bookmarks = normalized_bookmarks,
    }
end

function APIClient:buildMetadataPullPayload(book_id, book_hash, book_file_id, file_format, device, device_id, pull_since, pull_limit, item_type)
    local payload = self:buildMetadataBatchPayload(
        book_id,
        book_hash,
        book_file_id,
        file_format,
        device,
        device_id,
        nil,
        {},
        {},
        pull_since,
        pull_limit
    )
    payload.syncMode = "pull"
    payload.type = item_type
    return payload
end

function APIClient:buildMetadataPullPath(book_id, book_hash, book_file_id, cursor, limit, item_type)
    local query = {}
    local normalized_hash = tostring(book_hash or ""):match("^%s*(.-)%s*$")
    if normalized_hash ~= "" then
        query[#query + 1] = "bookHash=" .. self:_urlEncode(normalized_hash)
    elseif book_id ~= nil and tostring(book_id) ~= "" then
        query[#query + 1] = "bookId=" .. self:_urlEncode(normalizeNumericId(book_id))
    elseif book_file_id ~= nil and tostring(book_file_id) ~= "" then
        query[#query + 1] = "bookFileId=" .. self:_urlEncode(normalizeNumericId(book_file_id))
    else
        return nil, "Book context is required"
    end

    local normalized_cursor = normalizeMetadataCursor(cursor)
    if normalized_cursor then
        query[#query + 1] = "cursor=" .. self:_urlEncode(normalized_cursor)
    end
    if type(self.device_id) == "string" and self.device_id ~= "" then
        query[#query + 1] = "deviceId=" .. self:_urlEncode(self.device_id)
    end

    local normalized_limit = tonumber(limit)
    if normalized_limit then
        normalized_limit = math.max(1, math.min(math.floor(normalized_limit), 500))
        query[#query + 1] = "limit=" .. tostring(normalized_limit)
    end

    local normalized_type = tostring(item_type or ""):match("^%s*(.-)%s*$"):lower()
    if normalized_type ~= "" then
        query[#query + 1] = "type=" .. self:_urlEncode(normalized_type)
    end

    return self:_apiPath("/syncs/metadata") .. "?" .. table.concat(query, "&")
end

function APIClient:pullMetadata(book_id, book_hash, book_file_id, cursor, limit, item_type)
    local path, path_error = self:buildMetadataPullPath(
        book_id,
        book_hash,
        book_file_id,
        cursor,
        limit,
        item_type
    )
    if not path then
        return false, path_error or "Book context is required", nil
    end
    local success, code, response = self:request("GET", path)
    if success and type(response) == "table" then
        return true, response, code
    end
    if success then
        return false, "Malformed response", code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:submitMetadataBatch(payload)
    local queued=self.device_token and payload and payload.syncMode~="pull"
        and (payload.rating or payload.annotations or payload.bookmarks)
    local path=queued and "/device/uploads/metadata" or "/syncs/metadata/batch"
    local success, code, response = require("grimmlink_delivery").send(self,"POST",self:_apiPath(path),payload,queued)
    if success and code==202 then return false,response,code end
    if success then
        if type(response) == "table" and type(response.push) == "table" and type(response.push.results) == "table" then
            response.results = response.push.results
        end
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:pullMetadataBatch(payload)
    return self:submitMetadataBatch(payload)
end

local function firstNonemptyString(...)
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        if type(value) == "string" and value ~= "" then return value end
    end
end

function APIClient:normalizeShelfObject(shelf)
    if type(shelf) ~= "table" then
        return nil
    end
    local shelf_id = tonumber(shelf.id or shelf.shelfId or shelf.shelf_id)
    local shelf_type = normalizeShelfType(shelf.type or shelf.shelf_type)
    local normalized = {
        id = shelf_id,
        shelfId = shelf_id,
        name = firstNonemptyString(shelf.name, shelf.title),
        type = shelf_type,
        shelfType = shelf_type,
        bookCount = tonumber(shelf.bookCount) or tonumber(shelf.book_count),
        description = firstNonemptyString(shelf.description),
        visibility = firstNonemptyString(shelf.visibility),
    }
    return normalized
end

function APIClient:normalizeShelfBookObject(book)
    if type(book) ~= "table" then
        return nil
    end
    local resolved_file_name = firstNonemptyString(book.fileName, book.originalFileName, book.original_file_name)
    local extension = extractExtension(firstNonemptyString(book.extension)) or extractExtension(resolved_file_name)
    local format = normalizeBookFormat(
        firstNonemptyString(book.fileFormat, book.file_format, book.bookType, book.book_type, extension)
    )
    local book_hash = firstNonemptyString(book.bookHash, book.hash)
    local normalized = {
        bookId = tonumber(book.bookId or book.id or book.book_id),
        bookFileId = tonumber(book.bookFileId or book.book_file_id),
        primaryContentSupported = book.primaryContentSupported == true,
        fileRevision = firstNonemptyString(book.fileRevision),
        title = firstNonemptyString(book.title),
        author = firstNonemptyString(book.author),
        fileName = resolved_file_name,
        originalFileName = firstNonemptyString(book.originalFileName, resolved_file_name),
        extension = extension,
        fileFormat = format,
        fileSizeKb = tonumber(book.fileSizeKb or book.file_size_kb),
        fileSize = tonumber(book.fileSize or book.file_size),
        seriesName = firstNonemptyString(book.seriesName, book.series_name),
        seriesNumber = tonumber(book.seriesNumber or book.series_number),
        language = firstNonemptyString(book.language),
        bookHash = book_hash,
        hash = book_hash,
    }
    return normalized
end

function APIClient:getShelves(shelf_type)
    local path = self:_apiPath("/shelves")
    local normalized_type = normalizeShelfType(shelf_type)
    if normalized_type == "magic" then path = self:_apiPath("/magic-shelves") end

    local success,code,response
    if self.device_token then
        success,code,response=self:request("GET",self:_apiPath("/device/cache/"..normalized_type.."/0"),nil,nil,5)
    end
    if not self.device_token or code==404 or code==429 then
        success,code,response=self:request("GET",path,nil,nil,math.max(30,self.timeout))
    end
    if success and type(response) == "table" then
        local raw_list = response
        if type(response.content) == "table" then
            raw_list = response.content
        elseif type(response.items) == "table" then
            raw_list = response.items
        end

        local normalized = {}
        if type(raw_list) == "table" then
            for _, shelf in ipairs(raw_list) do
                local normalized_shelf = self:normalizeShelfObject(shelf)
                if normalized_shelf and normalized_shelf.id and normalized_shelf.type == normalized_type then
                    normalized[#normalized + 1] = normalized_shelf
                else
                    return false, "Invalid shelf list", 502
                end
            end
        end
        return true, normalized, code, tonumber(response.cachedAt)
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

local readingFormats = { EPUB=true, PDF=true, CBZ=true, CBR=true, CB7=true, DJVU=true, FB2=true, MOBI=true, AZW3=true }
local function positiveInteger(n)
    return type(n) == "number" and n > 0 and n < 9007199254740992 and n % 1 == 0
end

function APIClient:getContinueReading(live)
    local ok,code,data
    if self.device_token and not live then
        ok,code,data=self:request("GET",self:_apiPath("/device/cache/continue/0"),nil,nil,5)
    end
    if not self.device_token or live or code==404 or code==429 then
        ok,code,data=self:request("GET",self:_apiPath("/continue-reading?limit=20"),nil,nil,15)
    end
    if not ok then return false, nil, code end
    if type(data) ~= "table" or type(data.items) ~= "table" or #data.items > 20
        or type(data.truncated) ~= "boolean" then return false, nil, 502 end
    local seen, items = {}, {}
    for i, book in pairs(data.items) do
        if not positiveInteger(i) or i > #data.items or type(book) ~= "table"
            or not positiveInteger(book.bookId) or not positiveInteger(book.bookFileId)
            or seen[book.bookId] or not readingFormats[book.fileFormat]
            or type(book.title) ~= "string" or not positiveInteger(book.lastRead)
            or (book.readStatus ~= "READING" and book.readStatus ~= "RE_READING") then
            return false, nil, 502
        end
        seen[book.bookId] = true
        -- Keep the local cache independent of arbitrary fields from a remote server.
        items[i] = {
            bookId=book.bookId, bookFileId=book.bookFileId, fileFormat=book.fileFormat,
            title=book.title:gsub("%c"," "), lastRead=book.lastRead, readStatus=book.readStatus,
            author=type(book.author) == "string" and book.author:gsub("%c"," ") or nil,
            fileSizeKb=positiveInteger(book.fileSizeKb) and book.fileSizeKb or nil,
            page=positiveInteger(book.page) and book.page or nil,
            percentage=type(book.percentage) == "number" and book.percentage >= 0 and book.percentage <= 100
                and book.percentage or nil,
        }
    end
    if #items ~= #data.items then return false, nil, 502 end
    return true, {items=items, truncated=data.truncated,cachedAt=tonumber(data.cachedAt)}, code
end

function APIClient:getCapabilities()
    local ok, code, data = self:request("GET", self:_apiPath("/capabilities"), nil, nil, 5)
    if not ok or type(data) ~= "table" or data.apiVersion ~= "v2" or type(data.features) ~= "table" then
        return nil, code
    end
    local features = {}
    for _, name in ipairs({"shelfDeltaV1", "shelfSnapshotV1", "progressRevisionV1", "progressHistoryV1", "regularShelfList",
        "magicShelfSync", "regularShelfMembershipWrite", "metadataApiSync", "readingSessions", "continueReadingV1"}) do
        if type(data.features[name]) == "boolean" then features[name] = data.features[name] end
    end
    features.shelfSnapshotV1 = features.shelfSnapshotV1 == true
    features.progressRevisionV1 = features.progressRevisionV1 == true
    features.progressHistoryV1 = features.progressHistoryV1 == true
    features.continueReadingV1 = features.continueReadingV1 == true
    return features, code
end

function APIClient:getShelfChanges(id, kind, base, cached)
    return ShelfDelta.fetch(self, id, kind, base, cached and self.device_token~=nil)
end

function APIClient:getShelfBooks(shelf_id, shelf_type, use_snapshot)
    local normalized_type = normalizeShelfType(shelf_type)
    if normalized_type == "magic" then
        local ok, data, code = self:getShelfChanges(shelf_id, "magic")
        return ok, ok and data.books or data, code
    end
    local primary_path = self:_apiPath("/shelves/" .. tostring(shelf_id) .. "/items")
    local page_size = 100 -- Adapter V2 caps each response at 100 books.
    local books, seen_ids = {}, {}
    local offset = 0
    local token, total
    while true do
        local path = primary_path .. "?limit=" .. page_size .. "&offset=" .. offset
        if token or (offset == 0 and use_snapshot ~= false) then
            path = path .. "&snapshot=" .. (token or "start")
        end
        local success, code, response = self:request("GET", path, nil, nil, math.max(30, self.timeout))
        if not success then return false, response or ("HTTP " .. tostring(code or "?")), code end
        if type(response) ~= "table" then return false, "Invalid Adapter shelf response", code end
        local page = response.content or response.items or response
        if token or use_snapshot == true or response.snapshotId ~= nil or response.total ~= nil or response.offset ~= nil then
            local id, count = response.snapshotId, response.total
            if type(id) ~= "string" or #id ~= 32 or not id:match("^[0-9a-f]+$")
                or type(count) ~= "number" or count < 0 or count > 50000 or count % 1 ~= 0
                or response.offset ~= offset or type(response.items) ~= "table"
                or #response.items ~= math.min(page_size, count - offset)
                or (token and (id ~= token or total ~= count)) or (not token and offset ~= 0) then
                return false, "Incomplete or changed shelf snapshot. Sync again.", code
            end
            token, total, page = id, count, response.items
        end
        if type(page) ~= "table" or #page > page_size or next(page) ~= nil and page[1] == nil then
            return false, "Invalid Adapter shelf response", code
        end
        -- Overlap adjacent pages so a shifted or repeated page is never used for cleanup.
        local start = 1
        if not token and offset > 0 then
            local boundary = self:normalizeShelfBookObject(page[1])
            if not boundary or boundary.bookId ~= books[#books].bookId then
                return false, "Adapter shelf changed while loading. Try syncing again.", code
            end
            start = 2
        end
        for i = start, #page do
            local book = self:normalizeShelfBookObject(page[i])
            if not book or not book.bookId or book.bookId < 1 or book.bookId % 1 ~= 0 or seen_ids[book.bookId] then
                return false, "Adapter returned invalid or duplicate shelf book IDs", code
            end
            seen_ids[book.bookId] = true
            books[#books + 1] = book
        end
        if token then
            if #books == total then return true, books, code end
            offset = #books
        else
            if #page < page_size then return true, books, code end
            offset = offset + #page - 1
        end
    end
end

function APIClient:getBooksInShelf(shelf_id, shelf_type)
    return self:getShelfBooks(shelf_id, shelf_type)
end

function APIClient:resolveDownloadHash(book_id, hinted_hash, timeout_sec, expected_file_id)
    if not expected_file_id and type(hinted_hash) == "string" then
        hinted_hash = hinted_hash:match("^%s*(.-)%s*$")
        -- KOReader/LuaJIT can stringify a function-valued metadata field as
        -- `function: 0x...`. That is not a content hash; ignore it and ask the
        -- Adapter for the verified current hash by book ID instead.
        if hinted_hash ~= "" and not hinted_hash:match("^function:") then
            return hinted_hash
        end
    end
    local success, code, response = self:request(
        "GET", self:_apiPath("/books/" .. normalizeNumericId(book_id) .. "/hash"), nil, nil, timeout_sec
    )
    if not success then return nil, response or ("HTTP " .. tostring(code or "?")), code end
    if expected_file_id and (type(response) ~= "table" or response.bookFileId ~= expected_file_id) then
        return nil, "The primary file changed", 409
    end
    if type(response) ~= "table" or tonumber(response.bookId) ~= tonumber(book_id)
        or type(response.bookHash) ~= "string" or response.bookHash == "" then
        return nil, "Adapter did not return a verified hash for this book"
    end
    return response.bookHash
end

function APIClient:resolveDownloadPath(book_id, opts)
    opts = opts or {}
    local file_id = tonumber(opts.book_file_id)
    if opts.primary_content_supported == true and file_id and file_id > 0 and file_id == math.floor(file_id) then
        return self:_apiPath("/books/" .. normalizeNumericId(book_id)
            .. "/primary-content?fileId=" .. normalizeNumericId(file_id))
    end
    local book_hash, hash_error = self:resolveDownloadHash(book_id, opts.book_hash, opts.request_timeout)
    if not book_hash then return nil, hash_error end
    return self:_apiPath("/books/" .. normalizeNumericId(book_id)
        .. "/content?hash=" .. self:_urlEncode(book_hash))
end

--- Download a book file with progress reporting.
-- opts (optional table):
--   timeout         number   total HTTP timeout in seconds (default: auto-scaled)
--   on_progress     function(bytes_so_far, total_bytes)  called periodically
--   is_cancelled    function() → bool  checked between chunks; aborts if true
--   expected_size_kb number   hint for timeout scaling when Content-Length absent
function APIClient:downloadBookToFile(book_id, dest_path, timeout_sec_or_opts)
    -- Accept both old-style (timeout_sec) and new-style (opts table) signatures.
    local opts = {}
    if type(timeout_sec_or_opts) == "table" then
        opts = timeout_sec_or_opts
    elseif type(timeout_sec_or_opts) == "number" then
        opts.timeout = timeout_sec_or_opts
    end

    if not self.server_url or self.server_url == "" then
        return false, "Server URL not configured"
    end
    if not self:hasActiveSession() then
        local authenticated, message = self:testAuth(opts.request_timeout)
        if not authenticated then return false, message end
    end
    local download_path, path_error = self:resolveDownloadPath(book_id, opts)
    if not download_path then return false, path_error end

    local tmp_path = dest_path .. ".tmp"
    local expected_format = inferExpectedFormat(opts.expected_format, dest_path)
    local verified=self.reader_route~=nil
    local file, err = io.open(tmp_path, "wb")
    if not file then
        return false, "Cannot open temp file: " .. tostring(err)
    end

    local endpoint=Route.choose(self)
    if not endpoint then file:close() os.remove(tmp_path) return false,"No verified Adapter route" end
    local url = endpoint .. download_path
    self:log("info", "GrimmLink API: GET (binary)", url)

    -- Auto-scale timeout based on expected file size.
    -- 120s base + 1s per MB, minimum 120s.
    local timeout = opts.timeout
    if not timeout then
        local est_kb = tonumber(opts.expected_size_kb) or 0
        timeout = math.max(120, 120 + math.ceil(est_kb / 1024))
        -- Cap at 30 minutes for very large files.
        if timeout > 1800 then timeout = 1800 end
    end

    local protocol = url:match("^https://") and https or http

    -- Progress-tracking sink: wraps file writing with byte counting.
    local bytes_written = 0
    -- Use expected_size_kb from the book metadata as total size hint
    -- (Content-Length isn't available until after the request completes in LuaSocket).
    local total_bytes   = opts.expected_size_kb and (tonumber(opts.expected_size_kb) or 0) * 1024 or nil
    if total_bytes and total_bytes <= 0 then total_bytes = nil end
    local on_progress   = opts.on_progress
    local is_cancelled  = opts.is_cancelled
    local last_progress_time = 0

    local file_closed = false
    local function close_file()
        if not file_closed then
            file_closed = true
            file:close()
        end
    end

    local function progress_sink(chunk, sink_err)
        if chunk == nil then
            -- EOF: close file
            close_file()
            return nil
        end
        if chunk == "" then
            return 1
        end
        -- Check cancellation periodically (every chunk).
        if is_cancelled and is_cancelled() then
            close_file()
            os.remove(tmp_path)
            return nil, "cancelled"
        end
        local write_ok, write_err = file:write(chunk)
        if not write_ok then
            close_file()
            return nil, write_err
        end
        bytes_written = bytes_written + #chunk
        -- Report progress at most once per second to avoid overhead.
        local now = os.time()
        if on_progress and now ~= last_progress_time then
            last_progress_time = now
            on_progress(bytes_written, total_bytes)
        end
        return 1
    end

    -- Use a custom sink instead of ltn12.sink.file so we can track progress.
    local ok,code,response_headers,checksum
    if verified then
        close_file()
        os.remove(tmp_path)
        local transferred,reason,size,sha=require("grimmlink_verified_download").fetch(self,endpoint,download_path,
            tmp_path,timeout,opts,function(req,limit) return performHttp(self,protocol,req,limit) end)
        if not transferred then return false,reason end
        ok,code,bytes_written,checksum=true,200,size,sha
    else
        ok, code, response_headers = performHttp(self, protocol, {
            url = url,
            method = "GET",
            headers = {
                ["Authorization"] = "Bearer " .. self.session_token,
                ["Accept"] = "application/octet-stream",
            },
            redirect = false,
            sink = progress_sink,
            _grimmlink_output_path = tmp_path,
            _grimmlink_prepare_direct = close_file,
            _grimmlink_on_direct = function(bytes) bytes_written = bytes end,
        }, timeout)
    end
    -- Fire one final progress update so the UI shows 100%.
    if on_progress and bytes_written > 0 then
        on_progress(bytes_written, total_bytes or bytes_written)
    end

    -- Ensure file is closed regardless of how the request ended.
    close_file()

    if type(code) ~= "number" or code < 200 or code >= 300 then
        os.remove(tmp_path)
        -- Distinguish cancellation from real errors.
        if is_cancelled and is_cancelled() then
            return false, "Download cancelled"
        end
        local msg = "Download failed: HTTP " .. tostring(code or ok or "connection failed")
        self:log("warn", "GrimmLink download error:", msg)
        return false, msg
    end

    if bytes_written <= 0 then
        os.remove(tmp_path)
        return false, "Downloaded file is empty"
    end

    local content_type = ""
    if type(response_headers) == "table" then
        content_type = tostring(response_headers["content-type"] or response_headers["Content-Type"] or ""):lower()
        local declared = response_headers["content-length"] or response_headers["Content-Length"]
        if declared ~= nil then
            local length = tonumber(declared)
            if not length or length < 0 or length ~= math.floor(length) or length ~= bytes_written then
                os.remove(tmp_path)
                return false, "Downloaded file size does not match Content-Length"
            end
        end
    end
    if content_type:find("text/html", 1, true) or content_type:find("application/json", 1, true) then
        os.remove(tmp_path)
        return false, "Downloaded payload is not a book file (content-type=" .. content_type .. ")"
    end

    local prefix = readPrefix(tmp_path, 512)
    if looksLikeTextErrorPayload(prefix) then
        os.remove(tmp_path)
        return false, "Downloaded payload looks like an error page"
    end
    if isZipLikeExpectedFormat(expected_format) and not hasPrefix(prefix, "PK\003\004") then
        os.remove(tmp_path)
        return false, "Downloaded file signature is invalid for EPUB/CBZ"
    end
    if isPdfExpectedFormat(expected_format) and not hasPrefix(prefix, "%PDF-") then
        os.remove(tmp_path)
        return false, "Downloaded file signature is invalid for PDF"
    end
    if isPdfExpectedFormat(expected_format) and not hasPdfEofMarker(tmp_path) then
        os.remove(tmp_path)
        return false, "Downloaded PDF appears incomplete (missing EOF marker)"
    end

    local expected_size_kb = tonumber(opts.expected_size_kb) or 0
    if expected_size_kb > 0 then
        local expected_bytes = expected_size_kb * 1024
        local min_reasonable = math.max(4096, math.floor(expected_bytes * 0.10))
        if bytes_written < min_reasonable then
            os.remove(tmp_path)
            return false, "Downloaded file is unexpectedly small (" .. tostring(bytes_written) .. " bytes)"
        end
    end

    local rename_ok, rename_err = os.rename(tmp_path, dest_path)
    if not rename_ok then
        os.remove(tmp_path)
        return false, "Failed to save file: " .. tostring(rename_err)
    end

    return true, nil, checksum
end

-- ---------------------------------------------------------------------------
-- Async (non-blocking) download via background curl subprocess.
-- The main Lua thread is never blocked, so UIManager keeps processing events.
-- ---------------------------------------------------------------------------

--- Shell-escape a string for single-quoted sh arguments.
local function shquote(s)
    if not s then return "''" end
    return "'" .. tostring(s):gsub("'", "'\"'\"'") .. "'"
end

local function readTextFile(path)
    local file = io.open(path, "r")
    if not file then
        return nil
    end
    local value = file:read("*a")
    file:close()
    return value
end

local function removeAsyncRequestArtifacts(handle)
    if not handle then
        return
    end
    os.remove(handle.response_path)
    os.remove(handle.http_code_path)
    os.remove(handle.exit_code_path)
    os.remove(handle.pid_path)
    os.remove(handle.script_path)
end

local function allocateAsyncRequestPrefix()
    local data_dir = nil
    if DataStorage and type(DataStorage.getDataDir) == "function" then
        local ok, value = pcall(DataStorage.getDataDir, DataStorage)
        if ok and type(value) == "string" and value ~= "" then
            data_dir = value:gsub("/$", "")
        end
    end
    if not data_dir then
        local env_tmp = os.getenv("TMPDIR")
        if type(env_tmp) == "string" and env_tmp ~= "" then
            data_dir = env_tmp:gsub("/$", "")
        end
    end
    if not data_dir then
        return nil
    end

    local cache_dir = data_dir .. "/cache"
    if lfs and not lfs.attributes(cache_dir) then
        pcall(lfs.mkdir, cache_dir)
    end
    async_request_sequence = async_request_sequence + 1
    return string.format(
        "%s/grimmlink-async-%d-%d",
        cache_dir,
        os.time(),
        async_request_sequence
    )
end

--- Start a JSON GET in a background HTTP process.
--- Returns a pollable handle, or nil + an error string.
function APIClient:startAsyncJSONGet(path, opts)
    if self.device_token then return nil,"Use the native reader transport" end
    opts = opts or {}
    if not self.server_url or self.server_url == "" then
        return nil, "Server URL not configured"
    end
    if not self:hasActiveSession() then
        return nil, "No active Adapter session"
    end
    if not self:isAsyncJSONGetAvailable() then
        return nil, "Background HTTP tools are unavailable"
    end
    if type(path) ~= "string" or path == "" then
        return nil, "Request path is required"
    end

    local prefix = opts.temp_prefix or allocateAsyncRequestPrefix()
    if not prefix or prefix == "" then
        return nil, "Cannot allocate background request temporary files"
    end
    os.remove(prefix)

    local response_path = prefix .. ".json"
    local http_code_path = prefix .. ".http"
    local exit_code_path = prefix .. ".exit"
    local pid_path = prefix .. ".pid"
    local script_path = prefix .. ".sh"
    local timeout = math.max(5, math.min(math.floor(tonumber(opts.timeout) or self.timeout or 25), 60))
    local primary_url = self.server_url .. path
    local fallback_url = ""
    if self.fallback_url and self.fallback_url ~= "" and self.fallback_url ~= self.server_url then
        fallback_url = self.fallback_url .. path
    end
    local auth_token = self.session_token

    local script = string.format([[#!/bin/sh
export GL_TOKEN=%s
REQ_TIMEOUT=%d
REQ_PRIMARY=%s
REQ_FALLBACK=%s
REQ_BODY=%s
REQ_HTTP=%s
REQ_EXIT=%s
REQ_PID=%s

run_curl() {
  REQ_URL="$1"
  curl -s -S --max-time "$REQ_TIMEOUT" \
    -H "Authorization: Bearer $GL_TOKEN" \
    -H "Accept: application/json" \
    -o "$REQ_BODY" \
    -w "%%{http_code}" \
    "$REQ_URL" > "$REQ_HTTP" &
  echo $! > "$REQ_PID"
  wait $!
  return $?
}

run_wget() {
  REQ_URL="$1"
  REQ_HEADERS="${REQ_HTTP}.headers"
  wget -q --timeout="$REQ_TIMEOUT" --server-response \
    --header="Authorization: Bearer $GL_TOKEN" \
    --header="Accept: application/json" \
    -O "$REQ_BODY" \
    "$REQ_URL" 2> "$REQ_HEADERS" &
  echo $! > "$REQ_PID"
  wait $!
  REQ_STATUS=$?
  awk '/^  HTTP\// { code=$2 } END { if (code != "") print code; else print 0 }' "$REQ_HEADERS" > "$REQ_HTTP"
  rm -f "$REQ_HEADERS"
  return $REQ_STATUS
}

run_busybox_wget() {
  REQ_BUSYBOX="$1"
  REQ_URL="$2"
  "$REQ_BUSYBOX" wget -q -T "$REQ_TIMEOUT" \
    --header="Authorization: Bearer $GL_TOKEN" \
    --header="Accept: application/json" \
    -O "$REQ_BODY" \
    "$REQ_URL" &
  echo $! > "$REQ_PID"
  wait $!
  REQ_STATUS=$?
  if [ "$REQ_STATUS" -eq 0 ]; then
    echo 200 > "$REQ_HTTP"
  else
    echo 0 > "$REQ_HTTP"
  fi
  return $REQ_STATUS
}

run_request() {
  if command -v curl >/dev/null 2>&1; then
    run_curl "$1"
    return $?
  fi
  if command -v wget >/dev/null 2>&1; then
    run_wget "$1"
    return $?
  fi
  if [ -x /system/xbin/busybox ] && /system/xbin/busybox --list 2>/dev/null | /system/xbin/busybox grep -qx wget; then
    run_busybox_wget /system/xbin/busybox "$1"
    return $?
  fi
  if command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx wget; then
    run_busybox_wget "$(command -v busybox)" "$1"
    return $?
  fi
  echo 127 > "$REQ_EXIT"
  return 127
}

run_request "$REQ_PRIMARY"
REQ_STATUS=$?
REQ_HTTP_CODE=$(cat "$REQ_HTTP" 2>/dev/null)
if [ "$REQ_STATUS" -ne 0 ] && { [ -z "$REQ_HTTP_CODE" ] || [ "$REQ_HTTP_CODE" = "0" ] || [ "$REQ_HTTP_CODE" = "000" ]; } && [ -n "$REQ_FALLBACK" ]; then
  rm -f "$REQ_BODY" "$REQ_HTTP"
  run_request "$REQ_FALLBACK"
  REQ_STATUS=$?
fi
echo "$REQ_STATUS" > "$REQ_EXIT"
]],
        shquote(auth_token),
        timeout,
        shquote(primary_url),
        shquote(fallback_url),
        shquote(response_path),
        shquote(http_code_path),
        shquote(exit_code_path),
        shquote(pid_path)
    )

    local prepare_status = ffi.C.system("umask 077; : > " .. shquote(script_path) .. " && chmod 700 " .. shquote(script_path))
    if prepare_status ~= 0 then
        return nil, "Cannot prepare metadata pull script"
    end
    local script_file = io.open(script_path, "w")
    if not script_file then
        os.remove(script_path)
        return nil, "Cannot create metadata pull script"
    end
    script_file:write(script)
    script_file:close()

    local handle = {
        response_path = response_path,
        http_code_path = http_code_path,
        exit_code_path = exit_code_path,
        pid_path = pid_path,
        script_path = script_path,
        started_at = os.time(),
        timeout = timeout,
    }
    ffi.C.system("sh " .. shquote(script_path) .. " </dev/null >/dev/null 2>&1 &")
    return handle
end

function APIClient:startAsyncProgressPull(book_hash, opts)
    if not book_hash or book_hash == "" then
        return nil, "Book hash is required"
    end
    -- Session tokens live only in this APIClient instance. KOReader can restart
    -- while its credentials remain saved, so acquire a token before constructing
    -- the background request instead of treating a missing in-memory token as
    -- an unavailable async transport.
    if not self:hasActiveSession() then
        local authenticated, message = self:testAuth(opts and opts.timeout)
        if not authenticated then
            return nil, message or "Adapter authentication failed"
        end
    end
    local path = self:_apiPath("/progress/" .. self:_urlEncode(book_hash) .. "?reader=koreader")
    return self:startAsyncJSONGet(path, opts)
end

function APIClient:startAsyncMetadataPull(book_id, book_hash, book_file_id, cursor, limit, item_type, opts)
    opts = opts or {}
    if not self.server_url or self.server_url == "" then
        return nil, "Server URL not configured"
    end
    if not self:hasActiveSession() then
        local authenticated, message = self:testAuth()
        if not authenticated then return nil, message end
    end
    local path, path_error = self:buildMetadataPullPath(
        book_id,
        book_hash,
        book_file_id,
        cursor,
        limit,
        item_type
    )
    if not path then
        return nil, path_error or "Book context is required"
    end
    return self:startAsyncJSONGet(path, opts)
end

--- Poll a background JSON GET.
--- Returns status, response, HTTP code, details.
function APIClient:pollAsyncJSONGet(handle)
    if not handle then
        return "failed", "Missing metadata pull handle", nil, { transport_error = true }
    end

    local exit_text = readTextFile(handle.exit_code_path)
    if exit_text == nil then
        if os.time() - handle.started_at > handle.timeout + 10 then
            self:cancelAsyncJSONGet(handle)
            return "timeout", "Metadata pull timed out", nil, { transport_error = true }
        end
        local response_size = 0
        if lfs then
            local attr = lfs.attributes(handle.response_path)
            response_size = attr and attr.size or 0
        end
        return "running", nil, nil, { response_bytes = response_size }
    end

    local exit_code = tonumber(exit_text:match("%-?%d+")) or -1
    local http_text = readTextFile(handle.http_code_path) or ""
    local http_code = tonumber(http_text:match("%d%d%d"))
    local response_text = readTextFile(handle.response_path) or ""
    local parsed = nil
    if response_text ~= "" then
        parsed = select(1, self:parseJSON(response_text))
    end
    removeAsyncRequestArtifacts(handle)

    if exit_code == 0 and http_code and http_code >= 200 and http_code < 300 then
        if type(parsed) ~= "table" then
            return "failed", "Malformed response", http_code, {
                transport_error = false,
                malformed_response = true,
                exit_code = exit_code,
            }
        end
        return "done", parsed, http_code, {
            transport_error = false,
            exit_code = exit_code,
        }
    end
    if http_code and http_code > 0 then
        return "failed", self:extractErrorMessage(response_text, http_code), http_code, {
            transport_error = false,
            exit_code = exit_code,
        }
    end
    return "failed",
        response_text ~= "" and response_text or ("Background request failed (exit " .. tostring(exit_code) .. ")"),
        nil,
        { transport_error = true, exit_code = exit_code }
end

function APIClient:pollAsyncMetadataPull(handle)
    return self:pollAsyncJSONGet(handle)
end

function APIClient:cancelAsyncJSONGet(handle)
    if not handle then
        return
    end
    local pid = tonumber((readTextFile(handle.pid_path) or ""):match("%d+"))
    if pid and ffi then
        ffi.C.system("kill " .. tostring(pid) .. " 2>/dev/null")
        ffi.C.system("kill -9 " .. tostring(pid) .. " 2>/dev/null")
    end
    removeAsyncRequestArtifacts(handle)
end

function APIClient:cancelAsyncMetadataPull(handle)
    return self:cancelAsyncJSONGet(handle)
end

--- Check if async download is available (curl or wget + ffi.C.system).
-- Caches the result so the check runs only once per session.
function APIClient:isAsyncDownloadAvailable()
    if self.device_token then return false end
    if self._async_available ~= nil then
        return self._async_available
    end
    if not ffi then
        self:log("warn", "GrimmLink: FFI not available, async download disabled")
        self._async_available = false
        return false
    end
    -- Check if curl or wget exists.
    local has_tool = ffi.C.system("command -v curl >/dev/null 2>&1") == 0
                  or ffi.C.system("command -v wget >/dev/null 2>&1") == 0
    if not has_tool then
        -- Try busybox-style check
        has_tool = ffi.C.system("which curl >/dev/null 2>&1") == 0
                or ffi.C.system("which wget >/dev/null 2>&1") == 0
    end
    self._async_available = has_tool
    if not has_tool then
        self:log("warn", "GrimmLink: no curl/wget found, async download disabled")
    else
        self:log("info", "GrimmLink: async download available (curl/wget found)")
    end
    return has_tool
end

--- Check whether this KOReader build can launch the background request script.
--- Do not probe executables with ffi.C.system here: some Android/LuaJIT builds
--- return a non-zero wait status for a successful shell probe. The script itself
--- selects curl, wget, or Android BusyBox and reports exit 127 when none exists.
function APIClient:isAsyncJSONGetAvailable()
    if self.device_token then return false end
    if self._async_json_get_available ~= nil then
        return self._async_json_get_available
    end
    if not ffi then
        self._async_json_get_available = false
        return false
    end
    self._async_json_get_available = true
    return true
end

--- Start a background download and return a handle for polling.
-- Returns: handle table, or nil + error string.
function APIClient:startAsyncDownload(book_id, dest_path, opts)
    if self.device_token then return nil,"Use the native reader transport" end
    opts = opts or {}
    if not self.server_url or self.server_url == "" then
        return nil, "Server URL not configured"
    end
    if not self:hasActiveSession() then
        local authenticated, message = self:testAuth()
        if not authenticated then return nil, message end
    end
    local download_path, path_error = self:resolveDownloadPath(book_id, opts)
    if not download_path then return nil, path_error end

    local tmp_path    = dest_path .. ".tmp"
    local pid_path    = dest_path .. ".pid"
    local code_path   = dest_path .. ".exitcode"
    local script_path = dest_path .. ".dl.sh"
    local expected_format = inferExpectedFormat(opts.expected_format, dest_path)

    -- Remove stale artifacts from a previous interrupted download.
    os.remove(tmp_path)
    os.remove(pid_path)
    os.remove(code_path)
    os.remove(script_path)

    local url = self.server_url .. download_path
    self:log("info", "GrimmLink API: async GET (curl)", url)

    -- Auto-scale timeout: 180s base + 1s per MB, cap at 45 minutes.
    local timeout = opts.timeout
    if not timeout then
        local est_kb = tonumber(opts.expected_size_kb) or 0
        timeout = math.max(180, 180 + math.ceil(est_kb / 1024))
        if timeout > 2700 then timeout = 2700 end
    end

    -- Write a small shell script to avoid nested quoting issues.
    -- The script backgrounds curl and captures its PID with $! so that
    -- cancellation kills curl directly (killing the shell PID wouldn't
    -- propagate to the curl child process).
    -- Auth credentials are passed via environment variables to avoid
    -- shell interpretation of special characters ($, `, \) in passwords.
    local auth_token = self.session_token

    -- Build a shell script that tries curl first, then wget as fallback.
    -- Both are backgrounded and their PID is captured via $! for cancel support.
    local script = string.format([[#!/bin/sh
export GL_TOKEN=%s
DL_TIMEOUT=%d
DL_OUT=%s
DL_URL=%s
DL_PID=%s
DL_CODE=%s

if command -v curl >/dev/null 2>&1; then
  curl -s -S --fail --max-time "$DL_TIMEOUT" \
    -H "Authorization: Bearer $GL_TOKEN" \
    -H "Accept: application/octet-stream" \
    -o "$DL_OUT" \
    "$DL_URL" &
  echo $! > "$DL_PID"
  wait $!
  echo $? > "$DL_CODE"
elif command -v wget >/dev/null 2>&1; then
  wget -q --timeout="$DL_TIMEOUT" \
    --header="Authorization: Bearer $GL_TOKEN" \
    --header="Accept: application/octet-stream" \
    -O "$DL_OUT" \
    "$DL_URL" &
  echo $! > "$DL_PID"
  wait $!
  echo $? > "$DL_CODE"
else
  echo 127 > "$DL_CODE"
fi
]],
        shquote(auth_token),
        timeout,
        shquote(tmp_path),
        shquote(url),
        shquote(pid_path),
        shquote(code_path)
    )

    local prepare_status = ffi.C.system("umask 077; : > " .. shquote(script_path) .. " && chmod 700 " .. shquote(script_path))
    if prepare_status ~= 0 then
        return nil, "Cannot prepare download script"
    end
    local sf = io.open(script_path, "w")
    if not sf then
        os.remove(script_path)
        return nil, "Cannot create download script"
    end
    sf:write(script)
    sf:close()

    -- Make executable and run in background.
    -- IMPORTANT: KOReader wraps os.execute with a command runner that
    -- captures stdout/stderr and waits for the process to finish — the
    -- shell & operator has no effect.  We bypass that by calling the C
    -- system() function directly via FFI.  system("cmd &") forks a
    -- background shell and returns immediately.
    ffi.C.system("sh " .. shquote(script_path) .. " </dev/null >/dev/null 2>&1 &")
    self:log("info", "GrimmLink: async download launched via ffi.C.system, script=" .. script_path)

    return {
        dest_path       = dest_path,
        tmp_path        = tmp_path,
        pid_path        = pid_path,
        code_path       = code_path,
        script_path     = script_path,
        expected_bytes  = opts.expected_size_kb and (tonumber(opts.expected_size_kb) or 0) * 1024 or nil,
        expected_format = expected_format,
        started_at      = os.time(),
        timeout         = timeout,
    }
end

--- Poll an async download handle.
-- Returns: status, bytes_so_far, total_bytes, exit_code
-- status: "running", "done", "failed", "timeout"
-- exit_code: nil while running, number on completion (0=ok, 127=no curl/wget)
function APIClient:pollAsyncDownload(handle)
    if not handle then return "failed", 0, 0, nil end

    -- Check how many bytes have been written so far.
    local bytes_so_far = 0
    if lfs then
        local attr = lfs.attributes(handle.tmp_path)
        bytes_so_far = attr and attr.size or 0
    else
        local f = io.open(handle.tmp_path, "r")
        if f then bytes_so_far = f:seek("end") or 0; f:close() end
    end
    local total_bytes  = handle.expected_bytes

    -- Check if downloader has finished by looking for the exit code file.
    local code_exists = lfs and lfs.attributes(handle.code_path)
    if not code_exists then
        local f = io.open(handle.code_path, "r")
        if f then code_exists = true; f:close() end
    end
    if code_exists then
        local f = io.open(handle.code_path, "r")
        if f then
            local code_str = f:read("*l")
            f:close()
            local exit_code = tonumber(code_str)
            -- Clean up control files.
            os.remove(handle.pid_path)
            os.remove(handle.code_path)
            if handle.script_path then os.remove(handle.script_path) end

            if exit_code == 0 then
                local prefix = readPrefix(handle.tmp_path, 512)
                if looksLikeTextErrorPayload(prefix) then
                    self:log("warn", "GrimmLink: async payload looks like an error page")
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
                if isZipLikeExpectedFormat(handle.expected_format) and not hasPrefix(prefix, "PK\003\004") then
                    self:log("warn", "GrimmLink: async payload signature invalid for EPUB/CBZ")
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
                if isPdfExpectedFormat(handle.expected_format) and not hasPrefix(prefix, "%PDF-") then
                    self:log("warn", "GrimmLink: async payload signature invalid for PDF")
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
                if isPdfExpectedFormat(handle.expected_format) and not hasPdfEofMarker(handle.tmp_path) then
                    self:log("warn", "GrimmLink: async payload appears incomplete for PDF (missing EOF marker)")
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
                if bytes_so_far <= 0 then
                    self:log("warn", "GrimmLink: async payload is empty")
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
                if handle.expected_bytes and handle.expected_bytes > 0 then
                    local min_reasonable = math.max(4096, math.floor(handle.expected_bytes * 0.10))
                    if bytes_so_far < min_reasonable then
                        self:log("warn", "GrimmLink: async payload unexpectedly small")
                        os.remove(handle.tmp_path)
                        return "failed", bytes_so_far, total_bytes, exit_code
                    end
                end
                -- Download succeeded. Rename tmp → final.
                local rename_ok, rename_err = os.rename(handle.tmp_path, handle.dest_path)
                if rename_ok then
                    return "done", bytes_so_far, total_bytes, exit_code
                else
                    self:log("warn", "GrimmLink: rename failed:", rename_err)
                    os.remove(handle.tmp_path)
                    return "failed", bytes_so_far, total_bytes, exit_code
                end
            else
                -- Download tool failed.
                local reason = "exit code " .. tostring(exit_code)
                if exit_code == 127 then
                    reason = "curl/wget not found on device"
                elseif exit_code == 22 then
                    reason = "HTTP error (curl 22)"
                elseif exit_code == 28 then
                    reason = "timeout (curl 28)"
                elseif exit_code == 7 then
                    reason = "connection refused (curl 7)"
                elseif exit_code == 6 then
                    reason = "DNS lookup failed (curl 6)"
                end
                self:log("warn", "GrimmLink: download failed:", reason)
                os.remove(handle.tmp_path)
                return "failed", bytes_so_far, total_bytes, exit_code
            end
        end
    end

    -- Check for timeout (safety net in case curl's --max-time doesn't fire).
    local elapsed = os.time() - handle.started_at
    if elapsed > handle.timeout + 30 then
        -- Force-kill any lingering curl process.
        self:cancelAsyncDownload(handle)
        return "timeout", bytes_so_far, total_bytes
    end

    return "running", bytes_so_far, total_bytes
end

--- Cancel an async download by killing the curl process.
-- The PID file now contains curl's actual PID (not the shell wrapper),
-- so SIGTERM goes directly to curl.
function APIClient:cancelAsyncDownload(handle)
    if not handle then return end

    -- Try to read the PID and kill the curl process.
    -- Use ffi.C.system to bypass KOReader's blocking os.execute wrapper.
    local f = io.open(handle.pid_path, "r")
    if f then
        local pid_str = f:read("*l")
        f:close()
        local pid = tonumber(pid_str)
        if pid then
            ffi.C.system("kill " .. tostring(pid) .. " 2>/dev/null")
            -- If SIGTERM didn't work, force kill after a brief pause.
            ffi.C.system("kill -9 " .. tostring(pid) .. " 2>/dev/null")
        end
    end

    -- Clean up all artifacts.
    os.remove(handle.tmp_path)
    os.remove(handle.pid_path)
    os.remove(handle.code_path)
    if handle.script_path then
        os.remove(handle.script_path)
    end
end

function APIClient:addReadingBookToShelf(shelf_id, book_id)
    if not positiveInteger(shelf_id) or not positiveInteger(book_id) then return false, nil, 400 end
    local path = self:_apiPath("/shelves/" .. normalizeNumericId(shelf_id) .. "/items/" .. normalizeNumericId(book_id))
    local ok, code, row = self:request("PUT", path, nil, nil, 15)
    if not ok then return false, nil, code end
    if type(row) ~= "table" or row.shelfType ~= "regular" or row.shelfId ~= shelf_id
        or row.bookId ~= book_id or row.added ~= true then return false, nil, 502 end
    return true, nil, code
end

function APIClient:removeBookFromShelf(shelf_id, book_id, shelf_type)
    local normalized_type = normalizeShelfType(shelf_type)
    if normalized_type == "magic" then return false, "Magic shelves are read-only", 501 end
    local path = self:_apiPath("/shelves/" .. tostring(shelf_id) .. "/items/" .. tostring(book_id))
    local success, code, response = self:request("DELETE", path)

    if success then
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:getSupportedReadStatuses()
    local success, code, response = self:request("GET", self:_apiPath("/books/read-statuses"))
    if success and type(response) == "table" then
        local raw = response
        if type(response.statuses) == "table" then
            raw = response.statuses
        end
        if type(raw) ~= "table" then
            return false, "invalid_status_payload", code
        end
        local statuses = {}
        for _, value in ipairs(raw) do
            if value ~= nil and tostring(value) ~= "" then
                statuses[#statuses + 1] = tostring(value):upper()
            end
        end
        return true, statuses, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

function APIClient:updateBookReadStatus(book_id, status)
    local normalized_book_id = normalizeNumericId(book_id)
    local payload = {
        status = status and tostring(status):upper() or nil,
    }
    local success, code, response = self:request(
        "PUT",
        self:_apiPath("/books/" .. normalized_book_id .. "/status"),
        payload
    )
    if success then
        return true, response, code
    end
    return false, response or ("HTTP " .. tostring(code or "?")), code
end

return APIClient
