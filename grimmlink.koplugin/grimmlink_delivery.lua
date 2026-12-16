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
function M.send(api,method,path,body,queued)
    local db=api.receipt_db
    if not queued or not api.reader_route or not db then return api:request(method,path,body) end
    local fields={}
    for k,v in pairs(body) do if k~="timestamp" then fields[k]=v end end
    local key="upload4/"..require("ffi/sha2").sha256(api.reader_route.id..path..canonical(fields))
    local receipt=db:getPluginSetting(key)
    if type(receipt)=="string" and #receipt==64 and receipt:match("^%x+$") then
        local ok,code,result=api:request("GET",api:_apiPath("/device/receipts/"..receipt))
        if code==200 or code==404 then db:deletePluginSetting(key) end
        if code~=404 then return ok,code,result end
    end
    local ok,code,result=api:request(method,path,body)
    if ok and code==202 and type(result)=="table" and type(result.receipt)=="string" then
        db:savePluginSetting(key,result.receipt)
    end
    return ok,code,result
end
return M
