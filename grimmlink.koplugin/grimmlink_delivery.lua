-- Poll the receipt of this precise operation, even after a KOReader restart.
local M={}
local function canonical(x)
    if type(x)~="table" then
        local s=tostring(x)
        return type(x)..#s..":"..s
    end
    local rows={}
    for k,v in pairs(x) do rows[#rows+1]=canonical(k)..canonical(v) end
    table.sort(rows)
    return "{"..table.concat(rows).."}"
end
local function valid(op)
    return type(op)=="string" and #op==64 and op:match("^%x+$")
end

local function scope(api)
    if api and api.receipt_db and api.reader_route and api.reader_route.id then
        return "review4/"..api.reader_route.id.."/",api.receipt_db
    end
end

function M.rememberConflict(api,hash,result)
    local key,db=scope(api)
    if key and hash and result and valid(result.receipt) then
        db:savePluginSetting(key.."book/"..hash,result.receipt)
    end
end

-- A local decision may be made while offline. Save it before removing its link.
function M.reviewed(api,hash)
    local key,db=scope(api)
    if not key or not hash then return end
    local book=key.."book/"..hash
    local op=db:getPluginSetting(book)
    if not valid(op) then return end
    local pending=db:getPluginSetting(key.."pending") or {}
    pending[op]=true
    if db:savePluginSetting(key.."pending",pending) then
        db:deletePluginSetting(book)
        return true
    end
end

function M.flushReviews(api)
    local key,db=scope(api)
    if not key then return end
    local queue=key.."pending"
    local pending=db:getPluginSetting(queue)
    if type(pending)~="table" then return end
    local sent=0
    for op in pairs(pending) do
        if valid(op) then
            local ok,code,result=api:request("POST",api:_apiPath("/device/receipts/"..op.."/resolve"))
            if not ok or code~=200 or type(result)~="table" or result.status~="resolved"
                or result.receipt~=op or scope(api)~=key then return end
            -- A second review may have been saved while the job yielded.
            local current=db:getPluginSetting(queue) or {}
            current[op]=nil
            if next(current) then db:savePluginSetting(queue,current) else db:deletePluginSetting(queue) end
            sent=sent+1
            if sent>=8 then return end
        end
    end
end

local function recover(api,code,result,retries)
    if code~=409 or not retries or type(result)~="table" or result.status~="failed"
        or not valid(result.receipt) or retries[result.receipt] then return end
    retries[result.receipt]=true
    return api:request("POST",api:_apiPath("/device/receipts/"..result.receipt.."/retry"))
end

function M.send(api,method,path,body,queued,retries)
    local db=api.receipt_db
    if not queued or not api.reader_route or not db then return api:request(method,path,body) end
    local fields={}
    for k,v in pairs(body) do if k~="timestamp" then fields[k]=v end end
    local key="upload4/"..require("ffi/sha2").sha256(api.reader_route.id..path..canonical(fields))
    local receipt=db:getPluginSetting(key)
    if valid(receipt) then
        local ok,code,result=api:request("GET",api:_apiPath("/device/receipts/"..receipt))
        if code==409 and type(result)=="table" and result.receipt==receipt then
            local retried,status,data=recover(api,code,result,retries)
            if status then return retried,status,data end
        end
        if code==200 or code==404 then db:deletePluginSetting(key) end
        if code~=404 then return ok,code,result end
    end
    local ok,code,result=api:request(method,path,body)
    if code==409 and type(result)=="table" and result.status=="failed" and valid(result.receipt) then
        db:savePluginSetting(key,result.receipt)
        local retried,status,data=recover(api,code,result,retries)
        if status then return retried,status,data end
    end
    if ok and code==202 and type(result)=="table" and valid(result.receipt) then
        db:savePluginSetting(key,result.receipt)
    end
    return ok,code,result
end
return M
