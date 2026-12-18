-- The Adapter hashes every byte, including the prefix already on the reader.
-- Incoming bytes are isolated until the response is checked.
local M={}
local function length(path)
    local f=io.open(path,"rb")
    if not f then return 0 end
    local n=f:seek("end")
    f:close()
    return n or 0
end
local function copy(path,n,hash,target,pause)
    local f=io.open(path,"rb")
    if not f then return false end
    local since_pause=0
    while n>0 do
        local buf=f:read(math.min(65536,n))
        if not buf or #buf==0 or (target and not target:write(buf)) then f:close() return false end
        if hash then hash(buf) end
        n=n-#buf
        since_pause=since_pause+#buf
        if pause and since_pause>=512*1024 then
            since_pause=0
            if pause() then f:close() return false,"cancelled" end
        end
    end
    f:close()
    return true
end
function M.fetch(api,endpoint,path,tmp,timeout,opts,send)
    local sha=require("ffi/sha2")
    local id,query=path:match("/books/(%d+)/[%w%-]+%?(.+)$")
    if not id then return false,"Missing download identity" end
    local prefix=tmp..".part-"..sha.sha256(api.reader_route.id..":"..id..":"..query):sub(1,16)
    local offset=length(prefix)
    if api.route_pause and opts.on_transfer then opts.on_transfer(offset) end
    local incoming=tmp..".incoming"
    local out,err=io.open(incoming,"wb")
    if not out then return false,err end
    local function close()
        if out then local ok=out:close() out=nil return ok end
        return true
    end
    local bytes,last_progress=0,nil
    local function sink(chunk,problem)
        if problem then return nil,problem end
        if opts.is_cancelled and opts.is_cancelled() then return nil,"cancelled" end
        if not chunk then return 1 end
        if not out:write(chunk) then return nil,"Disk write failed" end
        bytes=bytes+#chunk
        if opts.on_progress and os.time()~=last_progress then
            last_progress=os.time()
            opts.on_progress(offset+bytes,(tonumber(opts.expected_size_kb) or 0)*1024)
        end
        return 1
    end
    local req={url=endpoint..api:_apiPath("/device/download/"..id.."?"..query.."&offset="..offset),
        headers={Authorization="Bearer "..api.device_token,Accept="application/x-grimmlink-book"},
        method="GET",redirect=false,sink=sink,_grimmlink_output_path=incoming,
        _grimmlink_prepare_direct=close,_grimmlink_on_direct=function(n) bytes=n end,
        _grimmlink_preserve_partial=true}
    local metrics=opts._metrics
    local started=metrics and metrics.now()
    local ok,code,headers=send(req,timeout)
    local closed=close()
    if metrics then
        metrics.transfer_ms=metrics.elapsed(started)
        metrics.offset=offset
    end
    local n=length(incoming)
    if not ok or type(code)~="number" then
        api.route_result=nil
        if n>0 and closed then
            if offset==0 then os.rename(incoming,prefix)
            else
                local f=io.open(prefix,"ab")
                if f then copy(incoming,n,nil,f,api.route_pause) f:close() end
            end
        end
        os.remove(incoming)
        return false,"Interrupted. Retry to resume."
    end
    headers=headers or {}
    local start=tonumber(headers["x-grimmlink-offset"] or headers["X-GrimmLink-Offset"])
    if not closed or code~=200 or start~=offset or n<68 or n~=bytes then
        os.remove(incoming)
        if code==200 then os.remove(prefix) end
        return false,"Incomplete transfer or changed file (HTTP "..code..")"
    end
    local tail=io.open(incoming,"rb")
    if not tail then return false,"Cannot verify transfer" end
    tail:seek("end",-68)
    local trailer=tail:read(68)
    tail:close()
    local hash=sha.sha256()
    local verifying=metrics and metrics.now()
    if api.route_pause and opts.on_verifying then opts.on_verifying(offset+n-68) end
    local dest=io.open(prefix,"ab")
    if not dest then os.remove(incoming) return false,"Cannot write download" end
    local saved,reason=true,nil
    if offset>0 then saved,reason=copy(prefix,offset,hash,nil,api.route_pause) end
    if saved then saved,reason=copy(incoming,n-68,hash,dest,api.route_pause) end
    local flushed=dest:close()
    os.remove(incoming)
    if reason=="cancelled" and flushed then return false,"Interrupted. Retry to resume." end
    if not saved or not flushed or trailer~="GL4:"..hash() or length(prefix)~=offset+n-68 then
        os.remove(prefix)
        return false,"SHA-256 mismatch. Retry for a fresh copy."
    end
    if not os.rename(prefix,tmp) then return false,"Cannot stage verified file" end
    if metrics then metrics.verify_copy_ms=metrics.elapsed(verifying) end
    return true,nil,offset+n-68,trailer:sub(5)
end
return M
