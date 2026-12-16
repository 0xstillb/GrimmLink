-- Reader-side maintenance never removes an existing book or its sidecar.
local M={}
local function fingerprint(path)
    local f=io.open(path,"rb")
    if not f then return end
    local hash=require("ffi/sha2").sha256()
    local size=0
    while true do
        local bytes=f:read(131072)
        if not bytes then break end
        hash(bytes)
        size=size+#bytes
    end
    f:close()
    return hash(),size
end

function M.audit(entries)
    local report={repair={},duplicates=0,unknown=0,count=0,bytes=0,issues={},shelves={}}
    local seen,hashes={},{}
    for _,entry in ipairs(entries) do
        local path=entry.path
        if not seen[path] then
            seen[path]=true
            report.count=report.count+1
            local hash,n=fingerprint(path)
            local reason
            if not hash then reason="Missing"
            elseif n==0 or (entry.sha and entry.sha~=hash) then reason="Changed or damaged"
            elseif not entry.sha then report.unknown=report.unknown+1 end
            if hash and n>0 then
                if hashes[hash] then report.duplicates=report.duplicates+1 end
                hashes[hash]=true
            end
            if reason then
                report.repair[entry.id]=path
                report.issues[#report.issues+1]=reason.." · "..entry.title
            end
            seen[path]=n or 0
            report.bytes=report.bytes+(n or 0)
        end
        report.shelves[entry.shelf]=(report.shelves[entry.shelf] or 0)+seen[path]
    end
    return report
end

-- Accept only anchors that still resolve to the same text in both editions.
function M.validate(old,new,settings)
    local function check(xp)
        assert(type(xp)=="string" and xp:match("^/") and old:isXPointerInDocument(xp)
            and new:isXPointerInDocument(xp))
        local text=old:getTextFromXPointer(xp)
        assert(type(text)=="string" and text:find("%S") and text==new:getTextFromXPointer(xp))
        assert(old:getEPubCFIFromXPointer(xp) and old:getEPubCFIFromXPointer(xp)==new:getEPubCFIFromXPointer(xp))
    end
    if settings.last_xpointer then check(settings.last_xpointer) end
    for _,a in ipairs(settings.annotations or {}) do
        check(a.page or a.pos0)
        if a.pos0 or a.pos1 then
            check(a.pos0)
            check(a.pos1)
            local t=old:getTextFromXPointers(a.pos0,a.pos1,false)
            assert(type(t)=="string" and #t>0 and t==new:getTextFromXPointers(a.pos0,a.pos1,false))
        end
    end
    return settings.last_xpointer~=nil or #(settings.annotations or {})>0
end

local function migrate(v)
    local DS=require("docsettings")
    assert(v.old:lower():match("%.epub$") and v.new:lower():match("%.epub$"))
    assert(DS:hasSidecarFile(v.old) and not DS:hasSidecarFile(v.new))
    local settings=DS:open(v.old).data
    local registry=require("document/documentregistry")
    local old,new
    local ok,matching=pcall(function()
        old=registry:openDocument(v.old)
        new=registry:openDocument(v.new)
        assert(old:loadDocument() and new:loadDocument())
        return M.validate(old,new,settings)
    end)
    if old then old:close() end
    if new then new:close() end
    assert(ok and matching and not DS:hasSidecarFile(v.new))
    local target=DS:open(v.new)
    for _,k in ipairs({"last_xpointer","annotations","cre_dom_version"}) do
        if settings[k] then target:saveSetting(k,settings[k]) end
    end
    return target:flush(nil,true)
end

function M.install(G,d,dialog)
    local _,T=d._,d.T
    local function selected(p)
        local list={}
        for _,s in ipairs(p:getShelfSelections()) do list[s.type.."/"..s.id]=s.name or tostring(s.id) end
        return list
    end
    function G:inspectLibrary()
        if self:_isShelfSyncRunning() then self:showMessage(_("Wait for Shelf Sync"),3) return end
        local root=self:shelfRoot()
        local list,entries=selected(self),{}
        for _,r in ipairs(self.db:getAllShelfSyncEntries()) do
            local shelf=list[(r.shelf_type or "regular").."/"..r.shelf_id]
            if r.local_path and r.local_path~="" and shelf then
                local stamp=self.db:getPluginSetting(root.."managed/"..r.book_id)
                entries[#entries+1]={id=tostring(r.book_id),title=r.remote_title or r.local_path,
                    path=r.local_path,shelf=shelf,sha=stamp and stamp.sha}
            end
        end
        self:showMessage(_("Checking local copies…"),2)
        self:runAdapterTask(function() return M.audit(entries) end,function(ok,r)
            if not ok or not r or not r.issues or root~=self:shelfRoot() then
                self:showMessage(_("Library check interrupted"),3) return
            end
            local lines={T(_("Library · %1 files · %2 MB"),r.count,math.ceil(r.bytes/1048576)),
                T(_("Missing or changed: %1 · Duplicates: %2"),#r.issues,r.duplicates),
                T(_("Without a saved checksum: %1"),r.unknown)}
            for name,n in pairs(r.shelves) do lines[#lines+1]=name.." · "..math.ceil(n/1048576).." MB" end
            local free=self:getAvailableDiskBytes(self.download_dir)
            if free then lines[#lines+1]=T(_("Free: %1 MB"),math.floor(free/1048576)) end
            local function page(at)
                local rows={}
                local text={}
                for i=at,math.min(at+6,#lines) do text[#text+1]=lines[i] end
                if at+7<=#lines then rows[#rows+1]={{_("Next"),function() page(at+7) end}} end
                if at>1 then rows[#rows+1]={{_("Previous"),function() page(at-7) end}} end
                if #r.issues>0 then
                    rows[#rows+1]={{_("Repair copies"),function()
                        self:showChoiceAction(_("Download fresh copies for the listed issues? Existing files are kept."),
                            _("Download"),_("Cancel"),function()
                                if root~=self:shelfRoot() then return end
                                self.db:savePluginSetting(root.."verified",false)
                                self:syncShelfNow(false,{repair=r.repair,force_full=true})
                            end)
                    end}}
                end
                rows[#rows+1]={{_("Close")}}
                dialog(table.concat(text,"\n"),rows)
            end
            for _,msg in ipairs(r.issues) do lines[#lines+1]=msg end
            page(1)
        end)
    end

    function G:showBookUpdates()
        local root=self:shelfRoot()
        local list,versions,seen=selected(self),{},{}
        for _,r in ipairs(self.db:getAllShelfSyncEntries()) do
            if list[(r.shelf_type or "regular").."/"..r.shelf_id] and not seen[r.book_id] then
                local v=self.db:getPluginSetting(root.."managed/"..r.book_id.."/previous")
                if v and v.new==r.local_path then versions[#versions+1]=v seen[r.book_id]=true end
            end
        end
        table.sort(versions,function(a,b) return a.at>b.at end)
        local function page(i)
            local v=versions[i]
            local rows={{{_("Check for updates"),function() self:previewShelf() end}}}
            local title=_("Book Updates · No retained editions")
            if v then
                title=T(_("Edition %1 of %2"),i,#versions).."\n"..(v.title or tostring(v.id))
                    .."\n".._("Original kept").." · "..os.date("%Y-%m-%d",v.at)
                local function confirm(copy)
                    self:showChoiceAction(copy and _("Copy matching EPUB positions and annotations to the unopened edition?")
                        or _("Use the original copy again? Both files will be kept."),_("Confirm"),_("Cancel"),function()
                        local current=((self.ui or {}).document or {}).file
                        local key=root.."managed/"..v.id
                        local stamp=self.db:getPluginSetting(key)
                        if self:_isShelfSyncRunning() or current==v.old or current==v.new or root~=self:shelfRoot()
                            or not stamp or not stamp.stamp or self.shelf_sync:managedFileStamp(v.new)~=stamp.stamp
                            or not v.previous or not v.previous.stamp or self.shelf_sync:managedFileStamp(v.old)~=v.previous.stamp then
                            self:showMessage(_("Close both books and verify the original files first."),4) return
                        end
                        if copy then
                            local ok,result=pcall(migrate,v)
                            self:showMessage(ok and result and _("Reading data copied.") or
                                _("Could not verify every anchor or the new book already has settings. Original kept."),5)
                        elseif self.db:restoreEdition(v.id,v.new,v.old) then
                            self.db:savePluginSetting(key,v.previous)
                            self.db:savePluginSetting(key.."/previous",false)
                            self.db:savePluginSetting(root.."verified",false)
                            self:showMessage(_("Original restored. Both copies kept."),4)
                        else self:showMessage(_("Could not restore this edition"),4) end
                    end)
                end
                rows[#rows+1]={{_("Copy reading data"),function() confirm(true) end},
                    {_("Restore original"),function() confirm(false) end}}
                if i>1 then rows[#rows+1]={{_("Previous"),function() page(i-1) end}} end
                if i<#versions then rows[#rows+1]={{_("Next"),function() page(i+1) end}} end
            end
            rows[#rows+1]={{_("Close")}}
            dialog(title,rows)
        end
        page(1)
    end
end
return M
