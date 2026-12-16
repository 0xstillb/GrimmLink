local Route=require("grimmlink_route")
local Library=require("grimmlink_library")
local Download=require("grimmlink_verified_download")
local Delivery=require("grimmlink_delivery")
describe("paired reader 4.0",function()
    local original,sha
    before_each(function()
        original=package.loaded["ffi/sha2"]
        -- Isolate protocol and filesystem tests from platform crypto bindings.
        local function hash(s)
            if s then
                local h=1
                for i=1,#s do h=(h*31+s:byte(i))%100000007 end
                return string.format("%064x",h)
            end
            local buf=""
            return function(chunk) if not chunk then return hash(buf) end buf=buf..chunk end
        end
        sha={sha256=hash,hmac=function(_,k,s) return hash(k..s) end}
        package.loaded["ffi/sha2"]=sha
    end)
    after_each(function() package.loaded["ffi/sha2"]=original end)
    it("races numeric addresses without putting bearer credentials on either socket",function()
        local sockets={}
        local net={gettime=function() return 123 end}
        net.tcp=function()
            local s={settimeout=function() end,connect=function() return nil,"timeout" end,
                send=function(self,bytes) assert.is_nil(bytes:match("Authorization")) return #bytes end,
                close=function(self) self.closed=true end}
            sockets[#sockets+1]=s
            return s
        end
        net.select=function(read,write)
            if #write>0 then return {},write end
            sockets[2].receive=function() return nil,"closed","HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nyes" end
            return {sockets[2]},{}
        end
        local url=Route.race(net,{"http://192.168.1.9:8085","http://100.64.0.2:8085"},"/device/route/id",
            {["X-Reader-Nonce"]="test",["X-Reader-Proof"]="proof"},function(raw) return raw=="yes" end,3)
        assert.are.equal("http://100.64.0.2:8085",url)
        assert.is_true(sockets[1].closed and sockets[2].closed)
    end)
    it("rejects an unsigned reply and remembers only the verified route",function()
        local api={reader_route={key="k",lan="https://lan",remote="https://remote",id="device"},
            route_nonce=function() return "n" end,device_token="grant",_apiPath=function(_,p) return p end,
            parseJSON=function() return {features={},connected=true,deviceId="device"} end}
        local calls=0
        api._performRequest=function(_,url,method,path,body,headers,timeout,anonymous)
            calls=calls+1
            assert.is_true(anonymous)
            local signed=sha.hmac(nil,sha.sha256("grant"),"reply:n:reply")
            return {success=true,response={message="reply",signature=url=="https://lan" and "bad" or signed}}
        end
        assert.are.equal("https://remote",(Route.choose(api)))
        assert.are.equal("https://remote",(Route.choose(api)))
        assert.are.equal(2,calls)
        api.reader_route.remote=nil
        api.reader_route.key="changed"
        assert.is_nil((Route.choose(api)))
    end)
    it("polls receipts on retries but sends changed items",function()
        local db={}
        function db:getPluginSetting(k) return self[k] end
        function db:savePluginSetting(k,v) self[k]=v end
        function db:deletePluginSetting(k) self[k]=nil end
        local calls={}
        local api={receipt_db=db,reader_route={id="d"},_apiPath=function(_,p) return p end}
        api.request=function(_,verb,path,body)
            calls[#calls+1]=verb
            if verb=="GET" then assert.is_nil(body) return true,200,{} end
            return true,202,{receipt=string.rep("a",64)}
        end
        for i=1,3 do
            Delivery.send(api,"POST","/upload",{rating=i==3 and 5 or 3,timestamp=i},true)
        end
        assert.are.same({"POST","GET","POST"},calls)
    end)
    it("resumes missing bytes and refuses an altered prefix",function()
        local tmp=os.tmpname()
        os.remove(tmp)
        local api={device_token="test",reader_route={id="d"},_apiPath=function(_,p) return p end}
        local function run(send)
            return Download.fetch(api,"http://adapter","/books/1/content?hash=verified",tmp,30,{},send)
        end
        local function partial(req)
            req.sink("abc")
            return nil,"timeout"
        end
        local function finish(hash)
            return function(req)
                assert.is_truthy(req.url:match("offset=3$"))
                req.sink("defGL4:"..hash)
                return 1,200,{["x-grimmlink-offset"]="3"}
            end
        end
        assert.is_false((run(partial)))
        assert.is_false((run(finish(sha.sha256("xyzdef")))))
        assert.is_nil(io.open(tmp))
        assert.is_false((run(partial)))
        assert.is_true((run(finish(sha.sha256("abcdef")))))
        local f=assert(io.open(tmp,"rb"))
        assert.are.equal("abcdef",f:read("*a"))
        f:close()
        os.remove(tmp)
    end)
    it("yields during verification and resumes a cancelled copy without publishing it",function()
        local tmp=os.tmpname()
        os.remove(tmp)
        local first=string.rep("a",512*1024)
        local data=first.."bc"
        local offset,verifying
        local api={device_token="test",reader_route={id="d"},_apiPath=function(_,p) return p end,
            route_pause=function() return true end}
        local opts={on_transfer=function(n) offset=n end,on_verifying=function(n) verifying=n end}
        local function run()
            return Download.fetch(api,"http://adapter","/books/1/content?hash=verified",tmp,30,opts,function(req)
                req.sink(data:sub(offset+1).."GL4:"..sha.sha256(data))
                return 1,200,{["x-grimmlink-offset"]=tostring(offset)}
            end)
        end
        assert.is_false((run()))
        assert.are.equal(0,offset)
        assert.are.equal(#data,verifying)
        assert.is_nil(io.open(tmp))
        api.route_pause=function() return false end
        assert.is_true((run()))
        assert.are.equal(#first,offset)
        local f=assert(io.open(tmp,"rb"))
        assert.is_true(data==f:read("*a"))
        f:close()
        os.remove(tmp)
    end)
    it("audits shared files once and reports missing or damaged copies",function()
        local tmp=os.tmpname()
        local f=assert(io.open(tmp,"wb"))
        f:write("sample") f:close()
        local r=Library.audit({{path=tmp,sha="wrong",id="1",title="A",shelf="One"},
            {path=tmp,id="1",title="A",shelf="Two"},{path=tmp..".missing",id="2",title="B",shelf="One"}})
        assert.are.equal(2,r.count)
        assert.are.equal(6,r.bytes)
        assert.are.equal(2,#r.issues)
        assert.are.equal(6,r.shelves.Two)
        os.remove(tmp)
    end)
    it("requires matching text, locations and CFI before copying reading data",function()
        local doc={isXPointerInDocument=function() return true end,getTextFromXPointer=function() return "text" end,
            getEPubCFIFromXPointer=function() return "cfi" end,getTextFromXPointers=function() return "highlight" end}
        local settings={last_xpointer="/pos",annotations={{page="/a",pos0="/b",pos1="/c"}}}
        assert.is_true(Library.validate(doc,doc,settings))
        local other=setmetatable({getTextFromXPointers=function() return "changed" end},{__index=doc})
        assert.has_error(function() Library.validate(doc,other,settings) end)
    end)
end)
