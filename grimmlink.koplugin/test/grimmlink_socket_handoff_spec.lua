describe("Android socket handoff", function()
    it("streams a download directly to its staged file without a response cache copy", function()
        local names = {"datastorage", "socket", "socket.http", "socket.url"}
        local originals = {}
        local target = "./test-direct-handoff.tmp"
        local modules = {
            { getDataDir = function() error("download should not create a cache file") end },
            { gettime = function() return 1 end },
            { request = function(req) assert.are.equal(1, req.sink("file data")); return 1, 200, {} end },
            { parse = function() return {path = "/books/1/primary-content", scheme = "https", host = "example"} end },
        }
        for i, name in ipairs(names) do originals[i] = package.loaded[name]; package.loaded[name] = modules[i] end
        local ok, handoff = pcall(dofile, "grimmlink_socket_handoff.lua")
        for i, name in ipairs(names) do package.loaded[name] = originals[i] end
        assert.is_true(ok)
        local prepared, bytes, timings = false, nil, {}
        local result, status = handoff.request({
            url = "http://example/books/1/primary-content", method = "GET",
            _grimmlink_output_path = target,
            _grimmlink_prepare_direct = function() prepared = true end,
            _grimmlink_on_direct = function(count) bytes = count end,
            sink = function(chunk) assert.is_nil(chunk); return 1 end,
        }, 10, function(work) return true, work() end, function() return false end,
            function(_, stage, ms, value) timings[stage] = {ms,value} end, false)
        local f = io.open(target, "rb")
        local body = f and f:read("*a")
        if f then f:close() end
        os.remove(target)
        assert.are.equal(1, result)
        assert.are.equal(200, status)
        assert.is_true(prepared)
        assert.are.equal(9, bytes)
        assert.same({0,200}, timings.first_chunk)
        assert.same({0,9}, timings.download_bytes)
        assert.are.equal("file data", body)
    end)

    it("removes a direct staged download when the worker fails or is cancelled", function()
        local names = {"datastorage", "socket", "socket.http", "socket.url"}
        local originals = {}
        local target = "./test-interrupted-handoff.tmp"
        local mode = "failed"
        local cancelled = false
        local modules = {
            { getDataDir = function() error("unexpected cache file") end },
            { gettime = function() return 1 end },
            { request = function(req)
                assert.are.equal(1, req.sink("partial"))
                if mode == "failed" then return nil, "closed" end
                return 1, 200, {}
            end },
            { parse = function() return {path = "/books/1/content", scheme = "https", host = "example"} end },
        }
        for i, name in ipairs(names) do originals[i] = package.loaded[name]; package.loaded[name] = modules[i] end
        local ok, handoff = pcall(dofile, "grimmlink_socket_handoff.lua")
        for i, name in ipairs(names) do package.loaded[name] = originals[i] end
        assert.is_true(ok)
        for _, current in ipairs({"failed", "cancelled"}) do
            mode, cancelled = current, false
            local result = handoff.request({
                url = "http://example/books/1/content", method = "GET",
                _grimmlink_output_path = target, _grimmlink_prepare_direct = function() end,
                _grimmlink_on_direct = function() error("must not publish partial data") end,
                sink = function() return 1 end,
            }, 10, function(work)
                local response = work()
                if mode == "cancelled" then cancelled = true end
                return true, response
            end, function() return cancelled end, function() end, false)
            assert.is_nil(result)
            local file = io.open(target, "rb")
            if file then file:close() end
            os.remove(target)
            assert.is_nil(file)
        end
    end)
    local function exerciseWorker(mode, auth_session, interactive, delayed)
        local names = {"datastorage", "socket", "socket.http", "socket.url"}
        local original, traces, buffer, connect_count, close_count = {}, {}, {}, 0, 0
        local clock, sent, cancelled = 0, false, false
        local polls = 0
        local tcp = {
            getpeername = function() return "192.168.1.116" end,
            settimeout = function() return 1 end,
            connect = function(_, host, port)
                assert.are.equal("192.168.1.116", host)
                assert.are.equal(8085, port)
                connect_count = connect_count + 1
                if delayed then return nil, "timeout" end
                return 1
            end,
            send = function(_, data) sent = true; return #data end,
            close = function() close_count = close_count + 1 end,
        }
        local modules = {
            { getDataDir = function()
                assert.is_false(auth_session == true or interactive == true, "control response must stay in memory")
                return "."
            end },
            { tcp = function() return tcp end, gettime = function() clock = clock + 0.1; return clock end,
              select = function() return {}, polls >= 2 and {tcp} or {} end },
            { request = function(req)
                assert.is_false(req.redirect)
                local connection = req.create()
                assert.are.equal(1, connection:connect("192.168.1.116", 8085))
                assert.is_nil(connection:connect("192.168.1.117", 8085))
                assert.are.equal(4, connection:send("test"))
                assert.are.equal(1, req.sink("response"))
                return 1, 200, {}
            end },
            { parse = function() return {host = "192.168.1.116", scheme = "http", port = "8085", path = auth_session and "/api/grimmlink/v2/auth/session" or "/healthcheck"} end },
        }
        for i, name in ipairs(names) do
            original[i] = package.loaded[name]
            package.loaded[name] = modules[i]
        end
        local ok, handoff = pcall(dofile, "grimmlink_socket_handoff.lua")
        for i, name in ipairs(names) do package.loaded[name] = original[i] end
        assert.is_true(ok)
        local lfs = require("lfs")
        local need_cache = not auth_session and not interactive and lfs.attributes("cache") == nil
        if need_cache then assert(lfs.mkdir("cache")) end
        local succeeded, result, code = pcall(handoff.request, {
            url = "http://192.168.1.116:8085" .. (auth_session and "/api/grimmlink/v2/auth/session" or "/healthcheck"),
            method = auth_session and "POST" or "GET",
            sink = function(chunk) if chunk then buffer[#buffer + 1] = chunk end; return 1 end,
        }, 4, function(work)
            assert.are.equal(1, connect_count)
            if mode ~= "success" then
                cancelled = mode == "cancelled"
                return false
            end
            return true, work()
        end, function() return cancelled end, function(label, stage, _, result)
            traces[#traces + 1] = {label, stage, result}
        end, interactive, delayed and function() polls=polls+1 end)
        if need_cache then lfs.rmdir("cache") end
        assert.is_true(succeeded, result)
        if delayed then assert.are.equal(2,polls) end
        if mode ~= "success" then
            assert.are.equal(1, close_count)
            assert.is_nil(result)
            return code, traces[2][3]
        end
        assert.are.equal(1, result)
        assert.are.equal(200, code)
        assert.are.equal(1, connect_count)
        assert.are.equal(1, close_count)
        assert.is_true(sent)
        assert.same({"response"}, buffer)
        assert.same({
            {auth_session and "session_create" or "adapter_health", "main_tcp", "connected"},
            {auth_session and "session_create" or "adapter_health", "worker_http_inherited", 200},
        }, traces)
    end

    it("yields between TCP connect polls without repeating the connection",function()
        exerciseWorker("success",false,true,true)
    end)

    it("uses stock HTTP with a short timeout and restores the timeout after errors", function()
        local names = {"datastorage", "socket", "socket.http", "socket.url"}
        local original = {}
        local calls = 0
        local http = { TIMEOUT = 60 }
        http.request = function(req)
            calls = calls + 1
            assert.are.equal(3, http.TIMEOUT)
            assert.is_nil(req.create)
            assert.is_false(req.redirect)
            if calls == 1 then return 1, 200, {} end
            error("unexpected private detail")
        end
        local modules = {{}, {gettime = function() return 1 end}, http, {
            parse = function() return {path = "/healthcheck", scheme = "http", host = "192.168.1.116"} end,
        }}
        for i, name in ipairs(names) do
            original[i] = package.loaded[name]
            package.loaded[name] = modules[i]
        end
        local ok, transport = pcall(dofile, "grimmlink_socket_handoff.lua")
        for i, name in ipairs(names) do package.loaded[name] = original[i] end
        assert.is_true(ok)
        local req = {url = "http://192.168.1.116:8085/healthcheck", method = "GET"}
        local function notCancelled() return false end
        local logged = {}
        local function record(_, phase, _, result)
            assert.are.equal("main_stock_http", phase)
            logged[#logged + 1] = result
        end
        local result, code = transport.requestInMain(req, 30, notCancelled, record)
        assert.are.equal(200, code)
        assert.are.equal(1, result)
        assert.are.equal(60, http.TIMEOUT)
        result, code = transport.requestInMain(req, 30, notCancelled, record)
        assert.is_nil(result)
        assert.are.equal("HTTP request failed (main LuaSocket)", code)
        assert.are.equal(60, http.TIMEOUT)
        assert.same({200, "request failed"}, logged)
    end)

    it("opens TCP once and sends HTTP over the same connection", function()
        exerciseWorker("success")
    end)

    it("returns a new session from worker memory without creating a cache file", function()
        exerciseWorker("success", true)
    end)

    it("returns an interactive response without accessing the disk cache", function()
        exerciseWorker("success", false, true)
    end)

    it("reports a worker failure when the user did not cancel", function()
        local err, trace = exerciseWorker("failure")
        assert.are.equal("HTTP worker did not complete (worker_http_inherited)", err)
        assert.are.equal("HTTP worker did not complete", trace)
    end)

    it("preserves the cancellation result when the user cancelled the worker", function()
        local err, trace = exerciseWorker("cancelled")
        assert.are.equal("cancelled", err)
        assert.are.equal("cancelled", trace)
    end)
end)
