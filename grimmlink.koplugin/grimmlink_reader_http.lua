local ok, android = pcall(require, "android")
local socket = require("socket")
local http = require("socket.http")
local json = require("json")
local mime = require("mime")

local M = {}

function M.supports(address)
    return ok and type(android.startReaderHttp) == "function"
        and type(address) == "string" and address:match("^https?://") ~= nil
        and (http.PROXY == nil or http.PROXY == "")
end

function M.request(req, timeout, cancelled)
    if cancelled() then return nil, "cancelled" end
    local payload = { url = req.url, method = req.method or "GET", headers = req.headers or {} }
    if req.source then
        local parts = {}
        while true do
            local part, err = req.source()
            if err then return nil, err end
            if not part then break end
            parts[#parts + 1] = part
        end
        payload.body = mime.b64(table.concat(parts))
    end
    local id = android.startReaderHttp(mime.b64(json.encode(payload)), math.ceil(timeout * 1000))
    local deadline = socket.gettime() + timeout
    local result
    while true do
        if cancelled() or socket.gettime() >= deadline then
            android.cancelReaderHttp(id)
            return nil, cancelled() and "cancelled" or "timeout"
        end
        result = android.pollReaderHttp(id)
        if result ~= "" then break end
        coroutine.yield()
    end
    result = json.decode(result)
    if result.error then return nil, result.error end
    if result.bodyFile then
        local file, open_error = io.open(result.bodyFile, "rb")
        if not file then
            os.remove(result.bodyFile)
            return nil, open_error
        end
        local failure
        if req.sink then
            local bytes_since_yield = 0
            while not cancelled() do
                local chunk, read_error = file:read(16 * 1024)
                if not chunk then failure = read_error; break end
                local accepted, sink_error = req.sink(chunk)
                if not accepted then failure = sink_error or "response write failed"; break end
                bytes_since_yield = bytes_since_yield + #chunk
                if bytes_since_yield >= 128 * 1024 then
                    bytes_since_yield = 0
                    coroutine.yield()
                end
            end
        end
        file:close()
        os.remove(result.bodyFile)
        if cancelled() then return nil, "cancelled" end
        if failure then return nil, failure end
    end
    if req.sink then req.sink(nil) end
    return 1, result.code, result.headers
end

return M
