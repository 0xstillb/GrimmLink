local DataStorage = require("datastorage")
local http = require("socket.http")
local socket = require("socket")
local url = require("socket.url")

local M = {}
local next_request = 0
local MAX_CONTROL_RESPONSE_BYTES = 256 * 1024

function M.supports(address)
    local parsed = type(address) == "string" and url.parse(address)
    return parsed and parsed.scheme == "http" and parsed.host
        and parsed.host:match("^%d+%.%d+%.%d+%.%d+$") ~= nil
        and (http.PROXY == nil or http.PROXY == "")
end

local function requestLabel(req)
    local path = (url.parse(req.url) or {}).path
    if path == "/healthcheck" then return "adapter_health" end
    if path and path:match("/api/grimmlink/v2/auth/session$") then return "session_create" end
    if path == "/api/grimmlink/v2/books/read-statuses" then return "session_check" end
    return req.method == "GET" and "adapter_read" or "adapter_write"
end

local function classify(err)
    local text = tostring(err or ""):lower()
    if text:find("timeout", 1, true) then return "timeout" end
    if text:find("refused", 1, true) then return "connection refused" end
    if text:find("unreachable", 1, true) then return "unreachable" end
    if text:find("closed", 1, true) then return "connection closed" end
    return "request failed"
end

function M.requestInMain(req, timeout, cancelled, trace)
    if cancelled() then return nil, "cancelled" end
    local started = socket.gettime()
    local budget = math.min(timeout, 3)
    local request = {}
    for key, value in pairs(req) do request[key] = value end
    request.redirect = false
    if req.sink then
        request.sink = function(chunk, err)
            if chunk and socket.gettime() - started > budget then return nil, "timeout" end
            return req.sink(chunk, err)
        end
    end
    local original_timeout = http.TIMEOUT
    http.TIMEOUT = budget
    local ok, result, status, headers = pcall(http.request, request)
    http.TIMEOUT = original_timeout
    local outcome = ok and type(status) == "number" and status or classify(ok and status or nil)
    trace(requestLabel(req), "main_stock_http", math.floor((socket.gettime() - started) * 1000 + 0.5), outcome)
    if not ok then return nil, "HTTP request failed (main LuaSocket)" end
    return result, status, headers
end

-- A connected socket's descriptor is inherited by KOReader's fork worker.
-- The custom create callback prevents LuaSocket from issuing a second connect.
local function onConnectedSocket(tcp, host, port)
    local connection = {}
    function connection:connect(request_host, request_port)
        if request_host ~= host or tonumber(request_port) ~= port then
            return nil, "unexpected socket target"
        end
        return 1
    end
    function connection:settimeout() return 1 end
    for _, name in ipairs({"send", "receive", "close", "dirty", "getfd"}) do
        connection[name] = function(_, ...) return tcp[name](tcp, ...) end
    end
    return connection
end

function M.request(req, timeout, run_worker, cancelled, trace, interactive, pause)
    local label = requestLabel(req)
    local function elapsed(started)
        return math.floor((socket.gettime() - started) * 1000 + 0.5)
    end
    if cancelled() then return nil, "cancelled" end

    local tcp, host, port
    if M.supports(req.url) then
        local parsed = url.parse(req.url)
        host, port = parsed.host, tonumber(parsed.port) or 80
        local err
        tcp, err = socket.tcp()
        if not tcp then
            trace(label, "main_tcp", 0, classify(err))
            return nil, classify(err) .. " (main TCP)", nil, true
        end
        local connect_budget = math.min(2, timeout)
        local poll = pause and socket.select and tcp.getpeername
        tcp:settimeout(poll and 0 or connect_budget, "b")
        tcp:settimeout(connect_budget, "t")
        local started = socket.gettime()
        local connected, err = tcp:connect(host, port)
        if poll and not connected and (err == "timeout" or err == "Operation already in progress") then
            -- Android opens sockets in the foreground. Yield to the input loop
            -- between polls, then hand off only a confirmed connection.
            local deadline = started + connect_budget
            err = "timeout"
            while socket.gettime() < deadline do
                if pause() then
                    tcp:close()
                    return nil, "cancelled"
                end
                local _, writable = socket.select({}, {tcp}, 0)
                if writable and writable[1] then
                    connected = tcp:getpeername()
                    if not connected then err = "connection refused" end
                    break
                end
            end
        end
        trace(label, "main_tcp", elapsed(started), connected and "connected" or classify(err))
        if not connected then
            tcp:close()
            return nil, classify(err) .. " (main TCP)", nil, true
        end
    end

    -- Session tokens and small control responses travel through the worker pipe.
    -- Keep the file path for bulk transfers to avoid holding book data in memory.
    local path
    local direct = not interactive and type(req._grimmlink_output_path) == "string"
        and type(req._grimmlink_prepare_direct) == "function" and type(req._grimmlink_on_direct) == "function"
    if direct then
        req._grimmlink_prepare_direct()
        path = req._grimmlink_output_path
    elseif not interactive and label ~= "session_create" then
        next_request = next_request + 1
        path = string.format("%s/cache/grimmlink-http-%d-%d-%d.tmp",
            DataStorage:getDataDir(), os.time(), math.floor(socket.gettime() * 1000) % 1000000, next_request)
    end
    local started = socket.gettime()
    local completed, result = run_worker(function()
        local protocol = req.url:match("^https://") and require("ssl.https") or http
        protocol.TIMEOUT = timeout
        local worker_req = {}
        for k, v in pairs(req) do worker_req[k] = v end
        if tcp then
            tcp:settimeout(math.min(timeout, interactive and 15 or 8), "b")
            tcp:settimeout(timeout, "t")
            worker_req.create = function() return onConnectedSocket(tcp, host, port) end
            worker_req.redirect = false
        end
        local file
        if path then
            file = io.open(path, "wb")
            if not file then return { error = "response cache unavailable" } end
        end
        local chunks, bytes, too_large = {}, 0, false
        local first_chunk_ms
        worker_req.sink = function(chunk, err)
            if err then return nil, err end
            if not chunk then return 1 end
            if file then
                if direct and not first_chunk_ms and #chunk > 0 then first_chunk_ms = elapsed(started) end
                local ok, write_err = file:write(chunk)
                if not ok then return nil, write_err end
                bytes = bytes + #chunk
                return 1
            end
            bytes = bytes + #chunk
            if bytes > MAX_CONTROL_RESPONSE_BYTES then
                too_large = true
                return nil, "control response too large"
            end
            chunks[#chunks + 1] = chunk
            return 1
        end
        local call_ok, request_ok, status, headers = pcall(protocol.request, worker_req)
        local closed = not file or file:close()
        if too_large then return { error = "control response too large" } end
        if not call_ok or not request_ok or not closed then return { error = "HTTP worker failed" } end
        if type(status) ~= "number" then return { error = classify(status) } end
        return { status = status, headers = headers, bytes = bytes, first_chunk_ms = first_chunk_ms,
            body = not file and table.concat(chunks) or nil }
    end)
    if tcp then tcp:close() end
    local stage = tcp and "worker_http_inherited" or "worker_http"
    local was_cancelled = cancelled()
    local status = completed and result and result.status
    local failure = (result and result.error)
        or (not completed and "HTTP worker did not complete")
        or "HTTP worker returned no result"
    trace(label, stage, elapsed(started), was_cancelled and "cancelled" or status or failure)
    if was_cancelled or not status then
        if path and not (direct and req._grimmlink_preserve_partial) then os.remove(path) end
        return nil, was_cancelled and "cancelled" or (failure .. " (" .. stage .. ")"), nil,
            not was_cancelled and failure == "HTTP worker launch failed"
    end
    if direct then
        if result.first_chunk_ms then
            trace(label, "first_chunk", result.first_chunk_ms, result.status)
            trace(label, "download_bytes", elapsed(started), result.bytes)
        end
        req._grimmlink_on_direct(result.bytes or 0)
        if req.sink then req.sink(nil) end
        return 1, result.status, result.headers
    end
    if not path then
        local body = result.body
        if type(body) ~= "string" then return nil, "missing HTTP worker response" end
        if req.sink then
            if #body > 0 then
                local invoked, accepted, sink_err = pcall(req.sink, body)
                if not invoked or not accepted then return nil, sink_err or "response write failed" end
            end
            req.sink(nil)
        end
        return 1, result.status, result.headers
    end
    local file = io.open(path, "rb")
    if not file then
        os.remove(path)
        return nil, "response cache unavailable"
    end
    local err
    if req.sink then
        local delivered = 0
        while not cancelled() do
            local chunk, read_err = file:read(32 * 1024)
            if not chunk then err = read_err; break end
            local invoked, accepted, sink_err = pcall(req.sink, chunk)
            if not invoked or not accepted then err = sink_err or "response write failed"; break end
            delivered = delivered + #chunk
            if delivered >= 256 * 1024 then
                delivered = 0
                coroutine.yield("continue")
            end
        end
    end
    file:close()
    os.remove(path)
    if cancelled() then return nil, "cancelled" end
    if err then return nil, err end
    if req.sink then req.sink(nil) end
    return 1, result.status, result.headers
end

return M
