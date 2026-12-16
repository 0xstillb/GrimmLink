-- Race only authenticated connect probes. A write goes to exactly one selected endpoint.
local M = {}
local function randomNonce()
    local file = io.open("/dev/urandom","rb")
    if not file then return end
    local bytes = file:read(16)
    file:close()
    if bytes and #bytes == 16 then
        return (bytes:gsub(".",function(c) return string.format("%02x",c:byte()) end))
    end
end

local function ipv4(url)
    local host,port = url:match("^http://(%d+%.%d+%.%d+%.%d+):?(%d*)$")
    return host,tonumber(port) or 80
end

-- Numeric HTTP addresses can be raced without blocking on DNS or a TLS handshake.
-- Bound every socket and response, and close the losing connection immediately.
local function race(net,urls,path,headers,verify,timeout,pause)
    local active = {}
    local function close(s)
        active[s]=nil
        s:close()
    end
    local deadline=net.gettime()+timeout
    for _,url in ipairs(urls) do
        local host,port=ipv4(url)
        local s=net.tcp()
        if s then
            s:settimeout(0)
            local ok,err=s:connect(host,port)
            if ok or err=="timeout" or err=="Operation already in progress" then
                active[s]={url=url,buf="",sent=0,request="GET "..path.." HTTP/1.1\r\nHost: "..host..":"..port
                    .."\r\nConnection: close\r\nX-Reader-Nonce: "..headers["X-Reader-Nonce"]
                    .."\r\nX-Reader-Proof: "..headers["X-Reader-Proof"].."\r\n\r\n"}
            else s:close() end
        end
    end
    local winner,data
    while next(active) and net.gettime()<deadline and not winner do
        local read,write={},{}
        for s,v in pairs(active) do
            local group=v.sent<#v.request and write or read
            group[#group+1]=s
        end
        local limit=math.max(0,deadline-net.gettime())
        local r,w=net.select(read,write,pause and math.min(limit,0.02) or limit)
        for _,s in ipairs(w or {}) do
            local v=active[s]
            local sent,err,last=s:send(v.request,v.sent+1)
            v.sent=sent or last or v.sent
            if err and err~="timeout" then close(s) end
        end
        for _,s in ipairs(r or {}) do
            local v=active[s]
            local chunk,err,partial=s:receive(4096)
            v.buf=v.buf..(chunk or partial or "")
            local head,body=v.buf:match("^(.-)\r\n\r\n(.*)$")
            local size=head and tonumber(head:lower():match("\r\ncontent%-length:%s*(%d+)"))
            if #v.buf>65536 or (head and not head:match("^HTTP/1%.[01] 200 ")) then close(s)
            elseif body and ((size and #body>=size) or err=="closed") then
                local status=verify(body)
                if status then winner,data=v.url,status break end
                close(s)
            elseif err and err~="timeout" then close(s) end
        end
        if not winner and pause and pause() then break end
    end
    for s in pairs(active) do close(s) end
    return winner,data
end
M.race=race

function M.choose(api,force)
    local cfg=api.reader_route
    if not cfg then return api.server_url end
    local now=os.time()
    local old=api.route_result
    if not force and old and old.key==cfg.key and now>=old.at and now-old.at<60 then
        return old.url,old.status
    end
    if not force and api.route_retry and now<api.route_retry and api.route_retry-now<=10 then return end
    api.route_result=nil
    local ok,sha=pcall(require,"ffi/sha2")
    local nonce=(api.route_nonce or randomNonce)()
    if not ok or not sha.sha256 or not sha.hmac or not nonce then return end
    local key=sha.sha256(api.device_token)
    local function mac(text) return sha.hmac(sha.sha256,key,text) end
    local headers={["X-Reader-Nonce"]=nonce,["X-Reader-Proof"]=mac("probe:"..nonce)}
    local path=api:_apiPath("/device/route/"..cfg.id)
    local function verify(reply)
        if type(reply)=="string" then reply=api:parseJSON(reply) end
        if type(reply)~="table" or type(reply.message)~="string" or
            mac("reply:"..nonce..":"..reply.message)~=reply.signature then return end
        local data=api:parseJSON(reply.message)
        if type(data)=="table" and data.deviceId==cfg.id and data.connected==true
            and type(data.features)=="table" then return data end
    end
    local urls={}
    if cfg.lan then urls[#urls+1]=cfg.lan end
    if cfg.remote and cfg.remote~=cfg.lan then urls[#urls+1]=cfg.remote end
    local have_net,net=pcall(require,"socket")
    local clock=have_net and net.gettime or os.time
    local start=clock()
    local chosen,status,code
    local budget=old and math.min(5,math.max(2,1+old.ms/200)) or 4
    if #urls==2 and ipv4(urls[1]) and ipv4(urls[2]) and have_net and net.select and net.tcp then
        chosen,status=race(net,urls,path,headers,verify,budget,api.route_pause)
    else
        if old and old.url==urls[2] then urls[1],urls[2]=urls[2],urls[1] end
        for _,url in ipairs(urls) do
            local r=api:_performRequest(url,"GET",path,nil,headers,budget,true)
            status=r.success and verify(r.response)
            if status then chosen=url break end
            code=r.code
        end
    end
    if not chosen then api.route_retry=os.time()+5 return nil,nil,code end
    api.route_retry=nil
    api.route_result={key=cfg.key,url=chosen,at=os.time(),status=status,
        source=chosen==cfg.lan and "local" or "remote",ms=math.floor((clock()-start)*1000+0.5)}
    return chosen,status,200
end
return M
