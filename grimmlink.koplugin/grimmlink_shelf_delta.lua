-- A revision always describes a complete, immutable membership list.
local M = {}
local function token(s,n)
    return type(s)=="string" and #s==n and s:match("^[a-f0-9]+$")
end
local function integer(n)
    return type(n)=="number" and n>=0 and n<9007199254740992 and n%1==0
end
local function index(base)
    if type(base)~="table" or not token(base.revision,64) or type(base.books)~="table"
        or #base.books~=base.total then return end
    local byId={}
    for _,b in ipairs(base.books) do
        if type(b)~="table" or not integer(b.bookId) or b.bookId==0 or not integer(b.bookFileId) or b.bookFileId==0 or byId[b.bookId] then return end
        byId[b.bookId]=b
    end
    return byId
end

local function read(api,id,kind,base,cached)
    local map=index(base)
    local path=api:_apiPath((cached and "/device/cache/" or "/shelf-sync/")..kind.."/"..id)
    local query=map and "?since="..base.revision or ""
    local books,seen={},{}
    local snapshot,revision,total,cachedAt
    local function insert(raw,updating)
        local b=api:normalizeShelfBookObject(raw)
        if not b or not integer(b.bookFileId) or b.bookFileId==0 or not integer(b.bookId) or b.bookId==0 or seen[b.bookId] then return false end
        if updating~=nil and (b.bookId~=raw.bookId or (map[b.bookId]~=nil)~=updating) then return false end
        seen[b.bookId]=true
        if updating==nil then books[#books+1]=b else map[b.bookId]=b end
        return true
    end
    repeat
        local ok,code,p=api:request("GET",path..query,nil,nil,math.max(30,api.timeout or 0))
        if not ok then return false,"HTTP "..tostring(code),code end
        if type(p)~="table" or p.shelfId~=id or p.shelfType~=kind or not integer(p.total)
            or (total and p.total~=total) then return end
        if not snapshot then revision,total,cachedAt=p.revision,p.total,tonumber(p.cachedAt) end
        if cached and (not cachedAt or (tonumber(p.ageSeconds) or 999)>180) then return end
        if not token(revision,64) then return end
        if p.mode=="delta" then
            if snapshot or not map or p.base~=base.revision or type(p.removed)~="table"
                or type(p.added)~="table" or type(p.updated)~="table" then return end
            for _,key in ipairs(p.removed) do
                if not map[key] then return end
                seen[key],map[key]=true,nil
            end
            for _,raw in ipairs(p.added) do if not insert(raw,false) then return end end
            for _,raw in ipairs(p.updated) do if not insert(raw,true) then return end end
            for _,old in ipairs(base.books) do if map[old.bookId] then books[#books+1]=map[old.bookId] end end
            for _,raw in ipairs(p.added) do books[#books+1]=map[tonumber(raw.bookId)] end
            if #books~=total then return end
            return true,{books=books,revision=revision,total=total,cachedAt=cachedAt,mode="delta"},200
        end
        if p.mode~="full" or not token(p.snapshotId,32) or (snapshot and snapshot~=p.snapshotId)
            or p.offset~=#books or type(p.items)~="table" or (#p.items==0 and total>0) then return end
        for _,raw in ipairs(p.items) do if not insert(raw) then return end end
        if #books>total then return end
        snapshot=p.snapshotId
        query="?snapshot="..snapshot.."&offset="..#books
    until #books==total
    return true,{books=books,revision=revision,total=total,cachedAt=cachedAt,mode="full"},200
end

function M.fetch(api,id,kind,base,cached)
    id=tonumber(id)
    if not integer(id) or id==0 or (kind~="regular" and kind~="magic") then return false,"Invalid shelf",400 end
    local ok,data,code=read(api,id,kind,base,cached)
    if cached and (ok==nil or code==404 or code==410 or code==429) then ok,data,code=read(api,id,kind,base) end
    if code==410 or (ok==nil and base) then ok,data,code=read(api,id,kind,nil) end
    if ok==nil then return false,"Incomplete shelf response",502 end
    return ok,data,code
end
return M
