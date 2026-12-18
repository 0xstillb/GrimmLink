package.path = table.concat({
    "./?.lua",
    "./?/init.lua",
    "./test/?.lua",
    "./test/?/init.lua",
    package.path,
}, ";")

local captured_request
local encoded_value
local next_http_response
local next_http_responses

package.preload["logger"] = function()
    return {
        info = function() end,
        warn = function() end,
        err = function() end,
        dbg = function() end,
    }
end

package.preload["ltn12"] = function()
    return {
        sink = {
            table = function(target)
                return function(chunk)
                    if chunk then
                        target[#target + 1] = chunk
                    end
                    return 1
                end
            end,
        },
        source = {
            string = function(value)
                local done = false
                return function()
                    if done then
                        return nil
                    end
                    done = true
                    return value
                end
            end,
        },
    }
end

package.preload["socket.http"] = function()
    return {
        request = function(arguments)
            captured_request = arguments
            local response = nil
            if arguments.url:find("/auth/session", 1, true) and not next_http_response then
                response = { body = '{"accessToken":"test-token"}', code = 200 }
            elseif type(next_http_responses) == "table" and #next_http_responses > 0 then
                response = table.remove(next_http_responses, 1)
            else
                response = next_http_response or {
                    body = '{"status":"ok"}',
                    code = 200,
                    headers = {},
                    ok = 1,
                }
            end
            if arguments.sink and response.body then
                arguments.sink(response.body)
            end
            return response.ok or 1, response.code or 200, response.headers or {}
        end,
    }
end

package.preload["ssl.https"] = function()
    return {
        request = function(arguments)
            captured_request = arguments
            local response = nil
            if arguments.url:find("/auth/session", 1, true) and not next_http_response then
                response = { body = '{"accessToken":"test-token"}', code = 200 }
            elseif type(next_http_responses) == "table" and #next_http_responses > 0 then
                response = table.remove(next_http_responses, 1)
            else
                response = next_http_response or {
                body = '{"status":"ok"}',
                code = 200,
                headers = {},
                ok = 1,
            }
            end
            if arguments.sink and response.body then
                arguments.sink(response.body)
            end
            return response.ok or 1, response.code or 200, response.headers or {}
        end,
    }
end

package.preload["json"] = function()
    return {
        encode = function(value)
            encoded_value = value
            if type(value) == "table" and value.message then
                return '{"message":"' .. value.message .. '"}'
            end
            if type(value) == "table" and value.status then
                return '{"status":"' .. tostring(value.status) .. '"}'
            end
            return "{}"
        end,
        decode = function(value)
            if value == '{"accessToken":"test-token"}' then
                return { accessToken = "test-token", username = "reader" }
            end
            if value == '{"nativeSync":{"status":"synced"}}' then
                return { nativeSync = { status = "synced" } }
            end
            if value == '{"nativeSync":{"status":"skipped"}}' then
                return { nativeSync = { status = "skipped" } }
            end
            if value == '{"bookId":12,"bookFileId":34,"bookHash":"verified-hash"}' then
                return { bookId = 12, bookFileId = 34, bookHash = "verified-hash" }
            end
            if value == '{"status":"ok","fraction":0.0033,"position":{"format":"PDF","page":55,"totalPages":16653},"updatedAt":"2026-11-09T12:00:00Z"}' then
                return { status = "ok", fraction = 0.0033,
                    position = { format = "PDF", page = 55, totalPages = 16653 },
                    updatedAt = "2026-11-09T12:00:00Z" }
            end
            if value == '{"status":"ok"}' then
                return { status = "ok" }
            end
            if value == '{"message":"bad"}' then
                return { message = "bad" }
            end
            if value == '{"statuses":["UNREAD","READING","READ","PAUSED","ABANDONED","RE_READING"]}' then
                return { statuses = { "UNREAD", "READING", "READ", "PAUSED", "ABANDONED", "RE_READING" } }
            end
            if value == '{"status":"ok","readStatus":"READ"}' then
                return { status = "ok", readStatus = "READ" }
            end
            if value == '{"ok":true,"items":[]}' then
                return { ok = true, items = {} }
            end
            if value == '{"ok":true,"items":[],"nextCursor":"2026-06-05T00:01:00Z"}' then
                return {
                    ok = true,
                    items = {},
                    nextCursor = "2026-06-05T00:01:00Z",
                }
            end
            error("invalid json")
        end,
    }
end

package.preload["ffi/sha2"] = function()
    return {
        md5 = function() return "0123456789abcdef0123456789abcdef" end,
        sha256 = function(s) return string.rep("f",64)..s end,
    }
end

local APIClient = require("grimmlink_api_client")

describe("GrimmLink API client", function()
    local client

    before_each(function()
        captured_request = nil
        next_http_response = nil
        next_http_responses = nil
        encoded_value = nil
        client = APIClient:new()
        client:init("http://example.com", "reader", "secret-password", false)
        client.session_token = "test-token"
    end)

    it("reselects a stale route on a read and never races or replays writes",function()
        client.device_token="glr_test"
        client.reader_route={id="reader"}
        client.route_result={at=os.time()}
        local calls=0
        client._performRequest=function()
            calls=calls+1
            if calls==2 then return {success=true,code=200,response={}} end
            return {success=false,transport_error=true,response="timeout"}
        end
        assert.is_true((client:request("GET","/books")))
        assert.are.equal(2,calls)
        client.route_result={at=os.time()}
        assert.is_false((client:request("POST","/books")))
        assert.are.equal(3,calls)
    end)

    it("checks paired connectivity with exactly one call despite upstream timeout",function()
        client.device_token="glr_test"
        client.session_token=client.device_token
        local count=0
        client._performRequest=function(_,url,method,path)
            count=count+1
            assert.matches("/device/connect$",path)
            assert.are.equal("GET",method)
            return {success=true,code=200,response={connected=true,features={},upstream={state="offline"}}}
        end
        local ok,r,code,details=client:checkConnection(30,12)
        assert.is_true(ok)
        assert.are.equal("offline",r.upstream.state)
        assert.are.equal("direct",details.connection_stage)
        assert.are.equal(1,count)
        assert.is_false(client:isAsyncDownloadAvailable())
        client:init("http://other","reader","secret-password",false)
        assert.is_nil(client.session_token)
        assert.is_nil(client.device_token)
    end)

    it("routes failed progress receipts through the HTTP client and confirms manual replay",function()
        local op=string.rep("a",64)
        client.device_token="glr_test"
        client.session_token=client.device_token
        client.reader_route={id="reader",key="paired"}
        client.route_result={key="paired",at=os.time(),url="http://example.com"}
        local db={}
        function db:getPluginSetting(k) return self[k] end
        function db:deletePluginSetting(k) self[k]=nil end
        function db:savePluginSetting(k,v) self[k]=v end
        client.receipt_db=db
        function client:parseJSON(body)
            if body=="done" then return {nativeSync={status="synced"}} end
            return {status=body,receipt=op}
        end
        local function response(status,body) return {code=status,body=body} end
        next_http_responses={response(202,"queued"),response(409,"failed"),response(409,"failed"),
            response(202,"queued"),response(200,"done")}
        local body={bookHash="abc",fileFormat="PDF",currentPage=12,timestamp=100}
        local ok,_,code=client:updateProgress(body)
        assert.is_false(ok)
        assert.are.equal(202,code)
        local _,failed,status=client:updateProgress(body)
        assert.are.equal(409,status)
        assert.are.equal("failed",failed.status)
        assert.are.equal("GET",captured_request.method)
        local _,queued=client:updateProgress(body,{})
        assert.are.equal("queued",queued.status)
        assert.are.equal("POST",captured_request.method)
        assert.matches("/device/receipts/"..op.."/retry$",captured_request.url)
        assert.is_true((client:updateProgress(body)))
        assert.are.equal("GET",captured_request.method)
        assert.are.equal(0,#next_http_responses)
    end)

    it("distinguishes queued, completed and live reviewed progress",function()
        client.device_token="glr_test"
        local sent={}
        client.request=function(_,method,path)
            sent[#sent+1]=path
            if #sent==1 then return true,202,{status="queued",receipt="receipt"} end
            return true,200,{readestProjection={status="synced"},nativeSync={status="skipped"}}
        end
        local item={bookHash="abc",fileFormat="PDF",currentPage=7,timestamp=100}
        local ok,data,code=client:updateProgress(item)
        assert.is_false(ok)
        assert.are.equal(202,code)
        assert.are.equal("queued",data.status)
        assert.is_true(client:updateProgress(item))
        item.reviewed=true
        assert.is_true(client:updateProgress(item))
        assert.matches("/device/uploads/progress/abc$",sent[1])
        assert.are.equal(sent[1],sent[2])
        assert.matches("/v2/progress/abc$",sent[3])
    end)

    it("prefers recent paired shelf snapshots and retries stale or absent data live",function()
        client.device_token="glr_test"
        local calls={}
        client.request=function(_,method,path)
            calls[#calls+1]=path
            local old=path:find("/device/cache",1,true)
            return true,200,{mode="full",shelfType="regular",shelfId=8,revision=string.rep("a",64),
                snapshotId=string.rep("c",32),items={},total=0,offset=0,
                cachedAt=old and 100 or nil,ageSeconds=old and 200 or nil}
        end
        local ok,data=client:getShelfChanges(8,"regular",nil,true)
        assert.is_true(ok)
        assert.is_nil(data.cachedAt)
        assert.matches("/device/cache/regular/8$",calls[1])
        assert.matches("/shelf%-sync/regular/8$",calls[2])
    end)

    it("only offers native reading positions for the requested book", function()
        client.request = function(_, method, path)
            assert.are.equal("GET", method)
            assert.matches("/history$", path)
            return true, 200, {bookHash="abc", items={
                {position={format="EPUB", xpointer="/body/1"}, fraction=0.4},
                {position={format="EPUB", cfi="epubcfi(/6/2)", page=2}},
                {position={format="EPUB", xpointer="123"}},
                {position={format="PDF", page=12}},
                {position={format="PDF", page=0}},
                {position={format="unknown", page=23}},
            }}
        end
        local ok, rows = client:getProgressHistory("abc")
        assert.is_true(ok)
        assert.are.equal(2, #rows)
        assert.are.equal("/body/1", rows[1].location)
        assert.are.equal(40, rows[1].percentage)
        assert.are.equal(12, rows[2].currentPage)
        assert.is_false(client:getProgressHistory("other"))
    end)

    it("hashes plain-text passwords into x-auth-key headers", function()
        local success = client:testAuth()
        assert.is_true(success)
        assert.are.equal("POST", captured_request.method)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/auth/session", 1, true) ~= nil)
        assert.are.equal("reader", captured_request.headers["x-auth-user"])
        assert.are.equal("0123456789abcdef0123456789abcdef", captured_request.headers["x-auth-key"])
    end)

    it("hashes 32-character plain passwords instead of treating them as stored MD5 keys", function()
        client:init("http://example.com", "reader", "5f4dcc3b5aa765d61d8327deb882cf99", false)

        local success = client:testAuth()
        assert.is_true(success)
        assert.are.equal("0123456789abcdef0123456789abcdef", captured_request.headers["x-auth-key"])
    end)

    it("returns useful auth errors", function()
        client:init("http://example.com", "", "", false)
        local success, message = client:testAuth()
        assert.is_false(success)
        assert.are.equal("Username not configured", message)

        client:init("http://example.com", "reader", "secret-password", false)
        next_http_response = {
            body = '{"message":"Unauthorized - Invalid credentials"}',
            code = 401,
            headers = {},
            ok = 1,
        }
        success, message = client:testAuth()
        assert.is_false(success)
        assert.is_true(tostring(message):find("Unauthorized") ~= nil)
    end)

    it("uses the reading session endpoints with bookType payloads", function()
        client:submitSession({
            bookId = 99,
            bookType = "PDF",
            startTime = "2026-05-07T00:00:00Z",
            endTime = "2026-05-07T00:01:00Z",
            durationSeconds = 60,
        })
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/reading-sessions", 1, true) ~= nil)

        client:submitSessionBatch(99, "hash-1", "PDF", "KOReader", "device-1", {})
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/reading-sessions/batch", 1, true) ~= nil)
    end)

    it("builds metadata batch payloads", function()
        local payload = client:buildMetadataBatchPayload(
            88,
            "hash-meta",
            900,
            "EPUB",
            "KOReader",
            "device-1",
            { dedupeKey = "r-1", value = 4, scale = 5 },
            { { dedupeKey = "a-1", text = "Highlight" } },
            { { dedupeKey = "b-1", title = "Bookmark" } },
            "2026-06-05T00:00:00Z",
            50
        )
        assert.are.equal(88, payload.bookId)
        assert.are.equal("hash-meta", payload.bookHash)
        assert.are.equal(900, payload.bookFileId)
        assert.are.equal("EPUB", payload.fileFormat)
        assert.are.equal("incremental", payload.syncMode)
        assert.are.equal("2026-06-05T00:00:00Z", payload.since)
        assert.are.equal("2026-06-05T00:00:00Z", payload.cursor)
        assert.are.equal(50, payload.limit)
        assert.are.equal(1, #payload.annotations)
        assert.are.equal(1, #payload.bookmarks)
    end)

    it("omits invalid metadata cursors from payloads", function()
        local payload = client:buildMetadataBatchPayload(
            88,
            "hash-meta",
            900,
            "EPUB",
            "KOReader",
            "device-1",
            nil,
            {},
            {},
            nil,
            50
        )

        assert.is_nil(payload.since)
        assert.is_nil(payload.cursor)

        payload = client:buildMetadataBatchPayload(
            88,
            "hash-meta",
            900,
            "EPUB",
            "KOReader",
            "device-1",
            nil,
            {},
            {},
            "function: 0x79a56e3318",
            50
        )

        assert.is_nil(payload.since)
        assert.is_nil(payload.cursor)
    end)

    it("submits metadata batch to the GrimmLink metadata batch endpoint", function()
        next_http_response = {
            body = '{"ok":true,"push":{"ok":true,"results":{"annotations":[],"bookmarks":[]}},"pull":{"ok":true,"items":[]}}',
            code = 200,
            headers = {},
            ok = 1,
        }
        local success, _, _ = client:submitMetadataBatch({
            schemaVersion = 1,
            syncMode = "incremental",
            bookId = 88,
            bookHash = "hash-meta",
            annotations = {},
            bookmarks = {},
        })
        assert.is_true(success)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/syncs/metadata/batch", 1, true) ~= nil)
    end)

    it("keeps book identity and file cursor scope on metadata pulls", function()
        next_http_response = {
            body = '{"ok":true,"items":[],"nextCursor":"2026-06-05T00:01:00Z"}',
            code = 200,
            headers = {},
            ok = 1,
        }

        local success = client:pullMetadata(
            88,
            "hash meta",
            900,
            "2026-06-05T00:00:00Z",
            50,
            "annotation"
        )

        assert.is_true(success)
        assert.are.equal("GET", captured_request.method)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/syncs/metadata?", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("bookHash=hash+meta", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("bookId=88", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("bookFileId=900", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("cursor=2026%-06%-05T00%%3A00%%3A00Z") ~= nil)
        assert.is_true(captured_request.url:find("limit=50", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("type=annotation", 1, true) ~= nil)
    end)

    it("uses bookFileId as metadata scope only and requires bookId or bookHash before auth", function()
        next_http_response = {
            body = '{"ok":true,"items":[]}',
            code = 200,
            headers = {},
            ok = 1,
        }

        assert.is_true(client:pullMetadata(88, nil, 900, nil, 50))
        assert.is_true(captured_request.url:find("bookId=88", 1, true) ~= nil)
        assert.is_true(captured_request.url:find("bookFileId=900", 1, true) ~= nil)

        captured_request = nil
        client.session_token = nil
        assert.is_false(client:pullMetadata(nil, nil, 900, nil, 50))
        assert.is_nil(client:startAsyncMetadataPull(nil, "  ", 900, nil, 50))
        assert.is_nil(captured_request)
    end)

    it("does not start a session for a paired metadata pull through the native transport", function()
        client.session_token = nil
        client.device_token = "glr_reader"
        local handle, reason = client:startAsyncMetadataPull(88, "hash", 900, nil, 50)
        assert.is_nil(handle)
        assert.are.equal("Use the native reader transport", reason)
        assert.is_nil(captured_request)
    end)

    it("keeps credentials and response bodies out of console logs in both modes", function()
        local logger = require("logger")
        local previous = logger.warn
        local messages = {}
        logger.warn = function(...) messages[#messages + 1] = table.concat({...}, " ") end
        for _, debug_mode in ipairs({false, true}) do
            client.debug_logging = debug_mode
            client:log("warn", "Authorization:", "Bearer", "private-secret")
            next_http_response = {body = "private-response", code = 501}
            client:request("GET", "/books?search=private-title")
        end
        logger.warn = previous
        local output = table.concat(messages, "\n")
        assert.is_truthy(output:find("501", 1, true))
        assert.is_nil(output:find("private", 1, true))
    end)

    it("rejects malformed successful metadata pull responses", function()
        next_http_response = {
            body = "not-json",
            code = 200,
            headers = {},
            ok = 1,
        }

        local success, message, code = client:pullMetadata(88, nil, nil, nil, 50)
        assert.is_false(success)
        assert.are.equal("Malformed response", message)
        assert.are.equal(200, code)
    end)

    it("parses and cleans up a completed background metadata pull", function()
        local prefix = os.tmpname()
        os.remove(prefix)
        local handle = {
            response_path = prefix .. ".json",
            http_code_path = prefix .. ".http",
            exit_code_path = prefix .. ".exit",
            pid_path = prefix .. ".pid",
            script_path = prefix .. ".sh",
            started_at = os.time(),
            timeout = 25,
        }
        local response_file = assert(io.open(handle.response_path, "w"))
        response_file:write('{"ok":true,"items":[]}')
        response_file:close()
        local http_file = assert(io.open(handle.http_code_path, "w"))
        http_file:write("200")
        http_file:close()
        local exit_file = assert(io.open(handle.exit_code_path, "w"))
        exit_file:write("0")
        exit_file:close()

        local status, response, code = client:pollAsyncMetadataPull(handle)

        assert.are.equal("done", status)
        assert.are.equal(200, code)
        assert.is_true(response.ok)
        assert.are.same({}, response.items)
        assert.is_nil(io.open(handle.response_path, "r"))
        assert.is_nil(io.open(handle.http_code_path, "r"))
        assert.is_nil(io.open(handle.exit_code_path, "r"))
    end)

    it("rejects malformed completed background metadata responses", function()
        local prefix = os.tmpname()
        os.remove(prefix)
        local handle = {
            response_path = prefix .. ".json",
            http_code_path = prefix .. ".http",
            exit_code_path = prefix .. ".exit",
            pid_path = prefix .. ".pid",
            script_path = prefix .. ".sh",
            started_at = os.time(),
            timeout = 25,
        }
        local response_file = assert(io.open(handle.response_path, "w"))
        response_file:write("not-json")
        response_file:close()
        local http_file = assert(io.open(handle.http_code_path, "w"))
        http_file:write("200")
        http_file:close()
        local exit_file = assert(io.open(handle.exit_code_path, "w"))
        exit_file:write("0")
        exit_file:close()

        local status, response, code, details = client:pollAsyncMetadataPull(handle)

        assert.are.equal("failed", status)
        assert.are.equal("Malformed response", response)
        assert.are.equal(200, code)
        assert.is_true(details.malformed_response)
    end)

    it("fetches supported read statuses from GrimmLink endpoint", function()
        next_http_response = {
            body = '{"statuses":["UNREAD","READING","READ","PAUSED","ABANDONED","RE_READING"]}',
            code = 200,
            headers = {},
            ok = 1,
        }

        local success, statuses = client:getSupportedReadStatuses()
        assert.is_true(success)
        assert.are.same({ "UNREAD", "READING", "READ", "PAUSED", "ABANDONED", "RE_READING" }, statuses)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/books/read-statuses", 1, true) ~= nil)
    end)

    it("updates read status through GrimmLink endpoint", function()
        next_http_response = {
            body = '{"status":"ok","readStatus":"READ"}',
            code = 200,
            headers = {},
            ok = 1,
        }

        local success, response = client:updateBookReadStatus(123, "read")
        assert.is_true(success)
        assert.are.equal("READ", response.readStatus)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/books/123/status", 1, true) ~= nil)
        local request_payload = type(captured_request.source) == "function" and captured_request.source() or nil
        assert.is_true(type(request_payload) == "string")
        assert.is_true(request_payload:find('"status":"READ"', 1, true) ~= nil)
    end)

    it("normalizes shelf book file format from extension when format is missing", function()
        local normalized = client:normalizeShelfBookObject({
            bookId = 321,
            title = "Demo",
            fileName = "demo_book.pdf",
            extension = "pdf",
        })
        assert.is_not_nil(normalized)
        assert.are.equal("pdf", normalized.extension)
        assert.are.equal("PDF", normalized.fileFormat)
    end)

    it("normalizes shelf book file format from filename extension when only fileName exists", function()
        local normalized = client:normalizeShelfBookObject({
            id = 654,
            title = "Demo EPUB",
            fileName = "demo_epub.epub",
        })
        assert.is_not_nil(normalized)
        assert.are.equal("epub", normalized.extension)
        assert.are.equal("EPUB", normalized.fileFormat)
    end)

    it("normalizes shelf book file format from mime type values", function()
        local normalized = client:normalizeShelfBookObject({
            id = 987,
            title = "Demo PDF Mime",
            fileFormat = "application/pdf",
            fileName = "demo_pdf.pdf",
        })
        assert.is_not_nil(normalized)
        assert.are.equal("pdf", normalized.extension)
        assert.are.equal("PDF", normalized.fileFormat)
    end)

    it("uses fallback URL temporarily without overwriting primary server_url", function()
        client:setFallbackUrl("https://backup.example.com")
        next_http_responses = {
            {
                body = nil,
                code = "timeout",
                headers = {},
                ok = nil,
            },
            {
                body = '{"status":"ok"}',
                code = 200,
                headers = {},
                ok = 1,
            },
        }

        local success, code, payload, _headers, details = client:request("GET", client:_apiPath("/capabilities"))
        assert.is_true(success)
        assert.are.equal(200, code)
        assert.are.equal("ok", payload.status)
        assert.are.equal("http://example.com", client.server_url)
        assert.is_true(details.used_fallback)
        assert.are.equal("https://backup.example.com/api/grimmlink/v2/capabilities", details.used_url)
        local last_failure = client:getLastPrimaryFailure()
        assert.is_true(type(last_failure) == "table")
        assert.are.equal("http://example.com", last_failure.url)
    end)

    it("clears last primary failure after primary recovers", function()
        client:setFallbackUrl("https://backup.example.com")
        next_http_responses = {
            {
                body = nil,
                code = "timeout",
                headers = {},
                ok = nil,
            },
            {
                body = '{"status":"ok"}',
                code = 200,
                headers = {},
                ok = 1,
            },
        }
        local ok_first = select(1, client:request("GET", client:_apiPath("/capabilities")))
        assert.is_true(ok_first)
        assert.is_not_nil(client:getLastPrimaryFailure())

        next_http_response = {
            body = '{"status":"ok"}',
            code = 200,
            headers = {},
            ok = 1,
        }
        local ok_second = select(1, client:request("GET", client:_apiPath("/capabilities")))
        assert.is_true(ok_second)
        assert.is_nil(client:getLastPrimaryFailure())
    end)

    it("uses dedicated fallback timeout when primary transport fails", function()
        client.timeout = 15
        client.fallback_timeout = 7
        client:setFallbackUrl("https://backup.example.com")
        next_http_responses = {
            {
                body = nil,
                code = "timeout",
                headers = {},
                ok = nil,
            },
            {
                body = nil,
                code = "timeout",
                headers = {},
                ok = nil,
            },
        }

        local ok, code, message, _headers, details = client:request("GET", client:_apiPath("/capabilities"))
        assert.is_false(ok)
        assert.is_nil(code)
        assert.is_true(type(message) == "string")
        assert.is_true(details.used_fallback)
        assert.are.equal(15, require("socket.http").TIMEOUT)
        assert.are.equal(7, require("ssl.https").TIMEOUT)
    end)

    it("centralizes the API prefix", function()
        assert.are.equal("/api/grimmlink/v2", client.api_prefix)
        assert.are.equal("/api/grimmlink/v2/progress/hash", client:_apiPath("/progress/hash"))
    end)

    it("opens a V2 session before a protected request and sends the bearer", function()
        client.session_token = nil
        local success = client:request("GET", client:_apiPath("/capabilities"))
        assert.is_true(success)
        assert.are.equal("Bearer test-token", captured_request.headers.Authorization)
        assert.is_nil(captured_request.headers["x-auth-key"])
    end)

    it("converts native PDF progress to the V2 position and fraction contract", function()
        next_http_response = { body = '{"nativeSync":{"status":"synced"}}', code = 200 }
        local success = client:updateProgress({
            bookHash = "book-hash", fileFormat = "PDF", progress = "55",
            currentPage = 55, totalPages = 16653, percentage = 0.33,
            timestamp = 1794225600, device = "KOReader", deviceId = "device-1",
        })
        assert.is_true(success)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/progress/book%-hash") ~= nil)
        assert.are.equal("PUT", captured_request.method)
        assert.are.equal(0.0033, encoded_value.fraction)
        assert.are.equal(55, encoded_value.position.page)
        assert.are.equal(16653, encoded_value.position.totalPages)
        assert.are.equal("koreader", encoded_value.source)
        assert.is_true(encoded_value.operationId:match("^[0-9a-f]+%-[0-9a-f]+%-[0-9a-f]+%-[0-9a-f]+%-[0-9a-f]+$") ~= nil)
    end)

    it("preserves conflicts and sends both progress preconditions without force", function()
        local revision = string.rep("f", 64)
        client.request = function(_, method, path, payload)
            assert.are.equal("PUT", method)
            assert.are.equal(110, payload.expectedUpdatedAt)
            assert.are.equal(revision, payload.expectedRevision)
            assert.is_nil(payload.force)
            return true, 200, { status = "conflict", conflictDetected = true, nativeSync = {status="skipped"} }
        end
        local ok, result = client:updateProgress({ bookHash = "book", fileFormat = "PDF", currentPage = 4,
            timestamp = 200, expectedRevision = revision, expectedUpdatedAt = 110 })
        assert.is_false(ok)
        assert.is_true(result.conflictDetected)
    end)

    it("accepts zero progress and rejects malformed or duplicate reading list items", function()
        local item = {bookId=3, bookFileId=12, title="Test", readStatus="READING", lastRead=100,
            fileFormat="EPUB", percentage=0, verifiedHash="untrusted", local_path="untrusted"}
        local data = {items={item},truncated=false}
        client.request=function(_,method,path)
            assert.are.equal("GET",method)
            assert.are.equal("/api/grimmlink/v2/continue-reading?limit=20",path)
            return true,200,data
        end
        local ok, result = client:getContinueReading()
        assert.is_true(ok)
        assert.are.equal(0,result.items[1].percentage)
        assert.is_nil(result.items[1].verifiedHash)
        assert.is_nil(result.items[1].local_path)
        data.items[2] = item
        assert.is_false(client:getContinueReading())
        data.items[2] = nil
        item.bookFileId = nil
        assert.is_false(client:getContinueReading())
    end)

    it("rejects a different primary file and validates the exact shelf write response", function()
        client.request=function(_,method,path)
            assert.are.equal("/api/grimmlink/v2/books/3/hash",path)
            return true,200,{bookId=3,bookFileId=9,bookHash="digest"}
        end
        local hash, err, code = client:resolveDownloadHash(3,"stale",15,8)
        assert.is_nil(hash)
        assert.are.equal(409,code)
        assert.are.equal("digest",client:resolveDownloadHash(3,nil,15,9))
        local added = {shelfId=4,bookId=3,shelfType="regular",added=true}
        client.request=function(_,method,path)
            assert.are.equal("PUT",method)
            assert.are.equal("/api/grimmlink/v2/shelves/4/items/3",path)
            return true,200,added
        end
        assert.is_true(client:addReadingBookToShelf(4,3))
        added.bookId=55
        assert.is_false(client:addReadingBookToShelf(4,3))
        assert.is_false(client:addReadingBookToShelf(-1,3))
    end)

    it("detects V2 features without assuming old servers support snapshots", function()
        client.request = function(_, method, path)
            assert.are.equal("/api/grimmlink/v2/capabilities", path)
            return true, 200, { apiVersion = "v2", features = { magicShelfSync = false, progressRevisionV1 = true } }
        end
        local caps = client:getCapabilities()
        assert.is_false(caps.magicShelfSync)
        assert.is_false(caps.shelfSnapshotV1)
        assert.is_false(caps.continueReadingV1)
        assert.is_true(caps.progressRevisionV1)
        client.request = function() return false, 503 end
        assert.is_nil(client:getCapabilities())
    end)

    it("does not acknowledge a skipped native position as synced", function()
        next_http_response = { body = '{"nativeSync":{"status":"skipped"}}', code = 200 }
        local success = client:updateProgress({
            bookHash = "book-hash", fileFormat = "EPUB", progress = "/body/DocFragment[1]",
            timestamp = 1794225600,
        })
        assert.is_false(success)
    end)

    it("uses the Book API epoch only when that source supplied the selected position", function()
        local payload = {source="book-api", bookUpdatedAt=200, updatedAt="1970-01-01T00:03:20Z",
            position={format="PDF",page=5}, revision=string.rep("a",64)}
        local ok, pos = client:normalizeProgressResponse("demo",payload,200)
        assert.is_true(ok)
        assert.are.equal(200,pos.timestamp)
        assert.are.equal(payload.revision,pos.revision)
        payload.source="koreader-native"
        payload.updatedAt="2026-11-09T12:00:00Z"
        local _, native = client:normalizeProgressResponse("demo",payload,200)
        assert.are.equal(1794225600,native.timestamp)
    end)

    it("maps a V2 page pull without turning 0.33 percent into 33 percent", function()
        next_http_response = { body = '{"status":"ok","fraction":0.0033,"position":{"format":"PDF","page":55,"totalPages":16653},"updatedAt":"2026-11-09T12:00:00Z"}', code = 200 }
        local success, progress = client:getProgress("book-hash")
        assert.is_true(success)
        assert.are.equal(0.33, progress.percentage)
        assert.is_true(progress.percentageIsPercent)
        assert.are.equal("55", progress.location)
        assert.are.equal(55, progress.currentPage)
    end)

    it("merges delta and preserves the previous shelf until commit",function()
        local base={revision=string.rep("a",64),total=2,books={{bookId=1,bookFileId=7},{bookId=2,bookFileId=8}}}
        client.request=function(_,_,path)
            assert.matches("regular/9%?since="..base.revision,path)
            return true,200,{mode="delta",base=base.revision,shelfId=9,shelfType="regular",total=2,
                revision=string.rep("b",64),removed={1},updated={{bookId=2,bookFileId=10}},
                added={{bookId=3,bookFileId=11}}}
        end
        local ok,page=client:getShelfChanges(9,"regular",base)
        assert.is_true(ok)
        assert.are.equal(10,page.books[1].bookFileId)
        assert.are.equal(3,page.books[2].bookId)
        assert.are.equal(8,base.books[2].bookFileId)
    end)

    it("restarts invalid delta once, checking full page continuity and duplicate books",function()
        local base={revision=string.rep("a",64),total=0,books={}}
        local calls=0
        client.request=function(_,_,path)
            calls=calls+1
            local response={mode="full",shelfId=2,shelfType="magic",revision=base.revision,total=2,
                snapshotId=string.rep("b",32),offset=0,items={{bookId=3,bookFileId=1}}}
            if calls==1 then
                response.mode="delta"
                response.base=base.revision
                response.added,response.updated,response.removed={},{},{42}
            elseif calls==2 then assert.matches("magic/2$",path)
            else
                assert.matches("offset=1$",path)
                response.offset=1
            end
            return true,200,response
        end
        assert.is_false(client:getShelfChanges(2,"magic",base))
        assert.are.equal(3,calls)
    end)

    it("lists magic shelves but rejects membership writes", function()
        client.request=function(_,method,path)
            assert.are.equal("GET",method)
            assert.matches("/magic%-shelves$",path)
            return true,200,{{type="magic",id=7,name="New"}}
        end
        local ok,rows=client:getShelves("magic")
        assert.is_true(ok)
        assert.are.equal("magic",rows[1].type)
        local success, _, code = client:removeBookFromShelf(7, 10, "magic")
        assert.is_false(success)
        assert.are.equal(501, code)
    end)

    it("uses the session from the first connection test for the second test", function()
        client.session_token = nil
        next_http_response = { body = '{"accessToken":"test-token"}', code = 200 }
        local ok, response, _, details = client:checkConnection(30, 12)
        assert.is_true(ok, response)
        assert.are.equal("session_create", details.connection_stage)
        assert.is_number(details.request_elapsed_ms)
        assert.are.equal("POST", captured_request.method)
        assert.are.equal("test-token", client.session_token)

        next_http_response = { body = '{"statuses":["UNREAD","READING","READ","PAUSED","ABANDONED","RE_READING"]}', code = 200 }
        ok, _, _, details = client:checkConnection(30, 12)
        assert.is_true(ok)
        assert.are.equal("session_check", details.connection_stage)
        assert.are.equal("GET", captured_request.method)
        assert.are.equal("Bearer test-token", captured_request.headers.Authorization)
        assert.is_nil(captured_request.headers["x-auth-key"])
        assert.is_truthy(captured_request.url:find("/books/read-statuses", 1, true))
        assert.are.equal("test-token", client.session_token)
    end)

    it("creates a new session only when the existing token is revoked or expires", function()
        client.session_token = "revoked-session"
        local calls = {}
        client._performRequest = function(self, _, method, path, _, _, timeout)
            calls[#calls + 1] = { method, path, timeout, self.session_token }
            if method == "GET" then
                return { success = false, code = 401, response = "Adapter session is invalid or expired." }
            end
            return { success = true, code = 200, response = { accessToken = "renewed-session" } }
        end
        assert.is_true(client:checkConnection(30, 12))
        assert.are.same({
            { "GET", "/api/grimmlink/v2/books/read-statuses", 12, "revoked-session" },
            { "POST", "/api/grimmlink/v2/auth/session", 30 },
        }, calls)
        assert.are.equal("renewed-session", client.session_token)
        client.session_expires_at = os.time() - 1
        calls = {}
        assert.is_true(client:checkConnection(30, 12))
        assert.are.equal(1, #calls)
        assert.are.equal("POST", calls[1][1])
    end)

    it("does not create another session when a data request gets an upstream 401", function()
        client.session_token = "existing-session"
        local methods = {}
        client._performRequest = function(_, _, method)
            methods[#methods + 1] = method
            return { success = false, code = 401, response = "Upstream authentication failed." }
        end
        local ok, code, message = client:request("GET", "/api/grimmlink/v2/progress/hash")
        assert.is_false(ok)
        assert.are.equal(401, code)
        assert.are.equal("Upstream authentication failed.", message)
        assert.same({"GET"}, methods)
        assert.are.equal("existing-session", client.session_token)
    end)

    it("renews a rejected Adapter session once before retrying the request", function()
        client.session_token = "expired-session"
        local requests = {}
        client._performRequest = function(api, _, method)
            requests[#requests + 1] = {method, api.session_token}
            if method == "POST" then
                return { success = true, code = 200, response = { accessToken = "renewed-session" } }
            end
            if api.session_token == "renewed-session" then
                return { success = true, code = 200, response = {} }
            end
            return { success = false, code = 401, response = "Adapter session is invalid or expired." }
        end
        assert.is_true(client:request("GET", "/api/grimmlink/v2/progress/hash"))
        assert.same({{"GET", "expired-session"}, {"POST"}, {"GET", "renewed-session"}}, requests)
    end)

    it("returns a transport failure before running Local health diagnostics when another route is available", function()
        client.session_token = nil
        local calls = {}
        client._performRequest = function(_, _, _, path)
            calls[#calls + 1] = path
            return { success = false, response = "timeout", transport_error = true, elapsed_ms = 2000 }
        end
        local ok, _, code, details = client:checkConnection(30, 12, true)
        assert.is_false(ok)
        assert.is_nil(code)
        assert.is_true(details.transport_error)
        assert.same({"/api/grimmlink/v2/auth/session"}, calls)
    end)

    it("reports a slow session probe even if the Adapter health endpoint is reachable", function()
        client.session_token = "existing-session"
        local calls = {}
        client._performRequest = function(_, _, method, path, _, _, timeout, without_auth)
            calls[#calls + 1] = { method, path, timeout, without_auth }
            if path == "/healthcheck" then
            return { success = true, code = 200, response = { status = "ok" }, elapsed_ms = 23 }
            end
            return { success = false, response = "timeout", transport_error = true, elapsed_ms = 12000 }
        end
        local ok, message, code, details = client:checkConnection(30, 12)
        assert.is_false(ok)
        assert.are.equal("timeout", message)
        assert.is_nil(code)
        assert.is_true(details.adapter_health_ok)
        assert.are.equal(12000, details.request_elapsed_ms)
        assert.are.equal(23, details.adapter_health_elapsed_ms)
        assert.are.equal("session_check", details.connection_stage)
        assert.are.equal("existing-session", client.session_token)
        assert.are.same({
            { "GET", "/api/grimmlink/v2/books/read-statuses", 12 },
            { "GET", "/healthcheck", 2, true },
        }, calls)
    end)

    it("includes the transport error from an unreachable Adapter health endpoint", function()
        client.session_token = "existing-session"
        client._performRequest = function(_, _, _, path)
            if path == "/healthcheck" then
                return { success = false, response = "connection refused", transport_error = true, elapsed_ms = 2000 }
            end
            return { success = false, response = "timeout", transport_error = true, elapsed_ms = 12000 }
        end
        local ok, _, _, details = client:checkConnection(30, 12)
        assert.is_false(ok)
        assert.is_false(details.adapter_health_ok)
        assert.are.equal("connection refused", details.adapter_health_error)
        assert.are.equal(2000, details.adapter_health_elapsed_ms)
    end)

    it("collects a direct TCP result and proxy state when HTTP probes time out", function()
        client.session_token = "existing-session"
        client._performRequest = function(_, _, _, path)
            if path == "/healthcheck" then
                return { success = false, response = "timeout", transport_error = true, elapsed_ms = 2000 }
            end
            return { success = false, response = "timeout", transport_error = true, elapsed_ms = 12000 }
        end
        client._probeDirectTcp = function(_, timeout)
            assert.are.equal(2, timeout)
            return { available = true, elapsed_ms = 8 }
        end
        local ok, _, _, details = client:checkConnection(30, 12)
        assert.is_false(ok)
        assert.is_true(details.direct_tcp_available)
        assert.are.equal(8, details.direct_tcp_elapsed_ms)
        assert.is_boolean(details.http_proxy_configured)
    end)

    it("does not replace an existing token when Grimmory rejects authentication upstream", function()
        client.session_token = "current-session"
        next_http_response = { body = '{"detail":"Invalid username or MD5 authentication key."}', code = 401 }
        local ok, _, code = client:checkConnection(30, 12)
        assert.is_false(ok)
        assert.are.equal(401, code)
        assert.are.equal("GET", captured_request.method)
        assert.are.equal("current-session", client.session_token)
    end)

    it("reads 1000 books from ten stable snapshot pages including an exact final page", function()
        local token, calls = string.rep("f", 32), 0
        client.request = function(_, _, path)
            local offset = calls * 100
            assert.is_truthy(path:find("&offset=" .. offset .. "&snapshot=" .. (calls == 0 and "start" or token), 1, true))
            local items = {}
            for n = 1,100 do items[n] = {bookId = offset + n} end
            calls = calls + 1
            return true, 200, {snapshotId = token, total = 1000, offset = offset, items = items}
        end
        local ok, books = client:getShelfBooks(3, "regular", true)
        assert.is_true(ok)
        assert.are.equal(10, calls)
        assert.are.equal(1000, #books)
    end)

    it("rejects expired, incomplete, mixed and duplicate snapshots without falling back mid-sync", function()
        for _, mode in ipairs({"expired", "short", "changed", "duplicate", "legacy", "offset", "total"}) do
            local token = string.rep("a", 32)
            client.request = function(_, _, path)
                if path:find("snapshot=start", 1, true) then
                    local items = {}
                    for n = 1,100 do items[n] = {bookId = n} end
                    return true, 200, {snapshotId = token, total = 101, offset = 0, items = items}
                end
                if mode == "expired" then return false, 410, "expired" end
                if mode == "legacy" then return true, 200, {{ bookId = 101 }} end
                return true, 200, {snapshotId = mode == "changed" and string.rep("b", 32) or token,
                    total = mode == "total" and 100 or 101, offset = mode == "offset" and 99 or 100,
                    items = mode == "short" and {} or {{bookId = mode == "duplicate" and 1 or 101}}}
            end
            assert.is_false(client:getShelfBooks(3, "regular", true))
        end
    end)

    it("fetches all V2 shelf pages and omits KOReader JSON null values", function()
        local first_page = {}
        local json_null = function() end
        for id = 1, 100 do first_page[id] = { bookId = id } end
        local paths = {}
        client.request = function(_, method, path, _, _, timeout)
            assert.are.equal("GET", method)
            assert.are.equal(30, timeout)
            paths[#paths + 1] = path
            if #paths == 1 then return true, 200, first_page end
            return true, 200, {
                { bookId = 100 },
                { bookId = 101, fileName = json_null, originalFileName = "book.epub",
                    fileFormat = json_null, bookHash = json_null, seriesName = json_null },
            }
        end
        local ok, books = client:getShelfBooks(3, "regular")
        assert.is_true(ok)
        assert.are.same({
            "/api/grimmlink/v2/shelves/3/items?limit=100&offset=0&snapshot=start",
            "/api/grimmlink/v2/shelves/3/items?limit=100&offset=99",
        }, paths)
        assert.are.equal(101, #books)
        assert.are.equal("book.epub", books[101].fileName)
        assert.are.equal("EPUB", books[101].fileFormat)
        assert.is_nil(books[101].bookHash)
        assert.is_nil(books[101].seriesName)
    end)

    it("rejects a partial shelf when a later request fails or its boundary shifts", function()
        local first_page = {}
        for id = 1, 100 do first_page[id] = { bookId = id } end
        client.request = function(_, _, path)
            if path:find("offset=0", 1, true) then return true, 200, first_page end
            return false, 504, "upstream timeout"
        end
        local ok, err, code = client:getShelfBooks(3, "regular")
        assert.is_false(ok)
        assert.are.equal("upstream timeout", err)
        assert.are.equal(504, code)
        client.request = function(_, _, path)
            if path:find("offset=0", 1, true) then return true, 200, first_page end
            return true, 200, { { bookId = 101 } }
        end
        ok, err = client:getShelfBooks(3, "regular")
        assert.is_false(ok)
        assert.is_truthy(err:find("changed", 1, true))
    end)

    it("resolves a shelf download's current hash by verified book ID", function()
        next_http_response = { body = '{"bookId":12,"bookFileId":34,"bookHash":"verified-hash"}', code = 200 }
        local hash = client:resolveDownloadHash(12)
        assert.are.equal("verified-hash", hash)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/books/12/hash", 1, true) ~= nil)
    end)

    it("uses the new download path only when the shelf advertises support", function()
        local book = client:normalizeShelfBookObject({ bookId = 12, bookFileId = 34,
            primaryContentSupported = true, language = "th" })
        assert.is_true(book.primaryContentSupported)
        assert.are.equal("th", book.language)
        client.resolveDownloadHash = function() error("must not look up hash") end
        local path = client:resolveDownloadPath(12, {
            book_file_id = book.bookFileId, primary_content_supported = book.primaryContentSupported,
        })
        assert.are.equal("/api/grimmlink/v2/books/12/primary-content?fileId=34", path)
    end)

    it("uses hash lookup with old Adapters and missing file IDs", function()
        local calls = 0
        client.resolveDownloadHash = function() calls = calls + 1; return "old-hash" end
        local old_book = client:normalizeShelfBookObject({ bookId = 12, bookFileId = 34 })
        assert.is_false(old_book.primaryContentSupported)
        local path = client:resolveDownloadPath(12, {
            book_file_id = old_book.bookFileId, primary_content_supported = old_book.primaryContentSupported,
        })
        assert.are.equal("/api/grimmlink/v2/books/12/content?hash=old-hash", path)
        path = client:resolveDownloadPath(12, { primary_content_supported = true })
        assert.are.equal("/api/grimmlink/v2/books/12/content?hash=old-hash", path)
        assert.are.equal(2, calls)
    end)

    it("downloads a PDF through the advertised primary-file route", function()
        local path = "./test-primary-download.pdf"
        next_http_response = { body = "%PDF-1.4\n%%EOF\n", code = 200,
            headers = { ["content-type"] = "application/pdf" } }
        local ok, err = client:downloadBookToFile(12, path, {
            book_file_id = 34, primary_content_supported = true, expected_format = "PDF",
        })
        assert.is_true(ok, tostring(err))
        assert.is_truthy(captured_request.url:find("/books/12/primary-content?fileId=34", 1, true))
        os.remove(path)
    end)

    it("rejects a download shorter than the declared Content-Length", function()
        local path = "./test-short-download.pdf"
        os.remove(path)
        next_http_response = { body = "%PDF-1.4\n%%EOF\n", code = 200,
            headers = { ["content-type"] = "application/pdf", ["content-length"] = "100" } }
        local ok = client:downloadBookToFile(12, path, {
            book_file_id = 34, primary_content_supported = true, expected_format = "PDF",
        })
        local file = io.open(path, "rb")
        if file then file:close() end
        os.remove(path)
        assert.is_false(ok)
        assert.is_nil(file)
    end)

    it("removes a partial file after the transport fails", function()
        local path = "./test-failed-download.pdf"
        os.remove(path)
        client.request_transport = function(req)
            req.sink("%PDF-1.4\n")
            return nil, "connection closed"
        end
        local ok = client:downloadBookToFile(12, path, {
            book_file_id = 34, primary_content_supported = true, expected_format = "PDF",
        })
        assert.is_false(ok)
        local file = io.open(path, "rb")
        if file then file:close() end
        os.remove(path)
        assert.is_nil(file)
        assert.is_nil(io.open(path .. ".tmp", "rb"))
    end)

    it("validates and publishes a direct worker download", function()
        local path = "./test-worker-download.pdf"
        local body = "%PDF-1.4\n%%EOF\n"
        os.remove(path)
        client.request_transport = function(req)
            req._grimmlink_prepare_direct()
            local file = assert(io.open(req._grimmlink_output_path, "wb"))
            assert(file:write(body))
            assert(file:close())
            req._grimmlink_on_direct(#body)
            return 1, 200, { ["content-length"] = tostring(#body), ["content-type"] = "application/pdf" }
        end
        local ok, err = client:downloadBookToFile(12, path, {
            book_file_id = 34, primary_content_supported = true, expected_format = "PDF",
        })
        local file = io.open(path, "rb")
        local saved = file and file:read("*a")
        if file then file:close() end
        os.remove(path)
        assert.is_true(ok, tostring(err))
        assert.are.equal(body, saved)
    end)

    it("includes Adapter pagination cursors in metadata pull and batch requests", function()
        local cursor = "m1.eyJ2IjoxfQ"
        client.device_id = "reader-1"
        local path = client:buildMetadataPullPath(12, "hash", nil, cursor, 20)
        assert.is_not_nil(path:find("cursor=m1%.eyJ2IjoxfQ"))
        assert.is_not_nil(path:find("deviceId=reader%-1"))
        local payload = client:buildMetadataBatchPayload(12, "hash", nil, "PDF", "device", "id", nil, {}, {}, cursor, 20)
        assert.are.equal(cursor, payload.cursor)
    end)

    it("ignores a Lua function marker as a hinted download hash", function()
        next_http_response = { body = '{"bookId":12,"bookFileId":34,"bookHash":"verified-hash"}', code = 200 }
        local hash = client:resolveDownloadHash(12, "function: 0x767bc81dce40")
        assert.are.equal("verified-hash", hash)
        assert.is_true(captured_request.url:find("/api/grimmlink/v2/books/12/hash", 1, true) ~= nil)
        assert.is_nil(captured_request.url:find("function", 1, true))
    end)
end)
