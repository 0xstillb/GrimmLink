-- One account, one complete list per shelf, one sequential download queue.
local M={}
local function key(s) return s.type.."/"..s.id end
local function rowKey(r) return (r.shelf_type or "regular").."/"..r.shelf_id.."/"..r.book_id end
local function account(p)
    return table.concat({p.server_url or "",p.remote_url or "",p.username or ""},"\n")
end
local function scope(p,shelves)
    local parts={account(p),tostring(p.download_dir),tostring(p.magic_download_dir),
        tostring(p.use_separate_magic_download_dir),tostring(p.shelf_use_original_filename),
        tostring(p.two_way_shelf_delete_sync),tostring(p.delete_sdr_on_book_delete)}
    for _,s in ipairs(shelves) do parts[#parts+1]=key(s) end
    return table.concat(parts,"\n")
end

-- Runs in the network worker. Never open the plugin database here.
local function fetch(api,shelves,bases,cached)
    local caps=api:getCapabilities() or {}
    local data={pages={},paused={},caps=caps}
    for _,s in ipairs(shelves) do
        local ok,page,code
        if s.type=="magic" and not (caps.magicShelfSync and caps.shelfDeltaV1) then
            code=501
        elseif caps.shelfDeltaV1 then
            ok,page,code=api:getShelfChanges(s.id,s.type,bases[key(s)],cached)
        end
        if s.type=="regular" and caps.regularShelfList~=false and (not caps.shelfDeltaV1
            or (not ok and (code==404 or code==405 or code==501))) then
            local books
            ok,books,code=api:getShelfBooks(s.id,"regular",caps.shelfSnapshotV1)
            if ok then page={books=books,total=#books,mode="full"} end
        end
        if ok then
            data.pages[key(s)]=page
        else
            local reason=(s.name or key(s)).." · HTTP "..tostring(code or "?")
            if s.type=="regular" then return false,reason end
            data.paused[#data.paused+1]=reason
        end
    end
    return true,data,200
end

local function assemble(p,shelves,data,bases,root)
    local c={stamp_prefix=root.."managed/",changed={},memberships={},books={},tracked={},reusable={},removals={},pending={},paused=data.paused,duplicates=0,
        pages=data.pages,signature=scope(p,shelves)}
    local union,members,skip,paths,counts,active,previous={},{},{},{},{},{},{}
    for _,row in ipairs(p.db:getAllShelfSyncEntries()) do
        c.tracked[rowKey(row)]=row
        local id=tostring(row.book_id)
        if not c.reusable[id] then c.reusable[id]=row end
        if row.local_path then paths[row.local_path]=(paths[row.local_path] or 0)+1 end
        counts[row.book_id]=(counts[row.book_id] or 0)+1
    end
    for _,s in ipairs(shelves) do
        local k=key(s)
        local page=c.pages[k]
        if page then
            if page.cachedAt then c.cachedAt=math.min(c.cachedAt or page.cachedAt,page.cachedAt) end
            active[k]=true
            c.signature=c.signature.."\n"..k.."="..(page.revision or "legacy")
            for _,old in ipairs((bases[k] or {}).books or {}) do previous[k.."/"..old.bookId]=old end
            if s.type=="regular" and p.two_way_shelf_delete_sync and data.caps.regularShelfMembershipWrite then
                for _,r in ipairs(p.db:getPendingShelfRemovals(s.id,"regular")) do
                    skip[rowKey(r)]=true
                    c.pending[#c.pending+1]=r
                end
            end
            for _,book in ipairs(page.books) do
                local id=tostring(book.bookId)
                local member=k.."/"..id
                members[member]=true
                if not skip[member] then
                    local old=previous[member]
                    local changed=old and ((old.bookFileId and book.bookFileId and old.bookFileId~=book.bookFileId)
                        or (old.fileRevision and book.fileRevision and old.fileRevision~=book.fileRevision)
                        or (old.fileSizeKb and book.fileSizeKb and old.fileSizeKb~=book.fileSizeKb))
                    local saved
                    if c.tracked[member] and (changed or p.api.reader_route) then
                        saved=p.db:getPluginSetting(c.stamp_prefix..id)
                        if saved and ((saved.file and book.bookFileId and saved.file~=book.bookFileId)
                            or (saved.revision and book.fileRevision and saved.revision~=book.fileRevision)
                            or (saved.size and book.fileSizeKb and saved.size~=book.fileSizeKb)) then changed=true end
                    end
                    if changed and c.tracked[member] then
                        c.changed[id]=not (saved and saved.file==book.bookFileId and saved.size==book.fileSizeKb and
                            saved.revision==book.fileRevision and
                            saved.stamp==p.shelf_sync:managedFileStamp(c.tracked[member].local_path))
                    end
                    if union[id] then
                        if union[id].bookFileId~=book.bookFileId then return nil,"Conflicting files · "..id end
                        c.duplicates=c.duplicates+1
                    else
                        union[id]=book
                        c.books[#c.books+1]=book
                        c.memberships[id]={}
                    end
                    local targets=c.memberships[id]
                    targets[#targets+1]=s
                end
            end
        end
    end
    for _,name in ipairs(c.paused) do c.signature=c.signature.."\npaused="..name end
    if p.use_separate_magic_download_dir then
        for _,targets in pairs(c.memberships) do
            if targets[1].type=="magic" then c.magic_dir=p:getShelfSyncTargetDownloadDir("magic") break end
        end
    end
    if #c.paused>0 or c.cachedAt then c.pending={} end
    if #c.paused==0 and not c.cachedAt then
        for mk,r in pairs(c.tracked) do
            local k=(r.shelf_type or "regular").."/"..r.shelf_id
            if active[k] and not members[mk] and not skip[mk] then
                -- A shared or previously unverified copy can only be unlinked.
                r.file=p.two_way_shelf_delete_sync==true and previous[mk]~=nil and c.pages[k].revision~=nil
                    and not union[tostring(r.book_id)] and counts[r.book_id]==1 and paths[r.local_path]==1
                    and r.downloaded_by_grimmlink==1 and r.local_path~=((p.ui or {}).document or {}).file
                if r.file then
                    local saved=p.db:getPluginSetting(c.stamp_prefix..r.book_id)
                    r.file=type(saved)=="table" and saved.stamp~=nil and saved.file==previous[mk].bookFileId
                        and saved.stamp==p.shelf_sync:managedFileStamp(r.local_path)
                end
                c.removals[#c.removals+1]=r
            end
        end
    end
    return c
end

function M.install(G,d)
    local UI,Dialog,_,T=d.UIManager,d.ButtonDialog,d._,d.T
    local function prefix(p) return "shelves34_"..d.stableTextHash(account(p),true).."/" end
    function G:shelfRoot() return prefix(self) end
    function G:savedShelves()
        if not self.db or not self.db.getPluginSetting then return end
        local value=self.db:getPluginSetting(prefix(self).."selected")
        if type(value)=="table" then return value end
        if self.db:getPluginSetting("shelves34_migrated") then return {} end
    end
    function G:getShelfSelections()
        local list=self:savedShelves()
        if list then return list end
        list={}
        for _,kind in ipairs({"regular","magic"}) do
            local id=tonumber(self["selected_"..kind.."_shelf_id"])
            if id and self["sync_"..kind.."_shelf_enabled"] then
                list[#list+1]={type=kind,id=id,name=self["selected_"..kind.."_shelf_name"] or tostring(id)}
            end
        end
        if #list==0 and tonumber(self.shelf_id) then
            list[1]={type=self.shelf_type=="magic" and "magic" or "regular",id=tonumber(self.shelf_id),name=self.shelf_name}
        end
        return list
    end
    function G:saveShelves(list)
        if self:_isShelfSyncRunning() or not self.db then return false end
        local chosen,first={},{}
        for _,kind in ipairs({"regular","magic"}) do
            for _,s in ipairs(list) do
                if s.type==kind then
                    first[kind]=first[kind] or s
                    chosen[#chosen+1]={type=kind,id=s.id,name=s.name}
                end
            end
        end
        if not self.db:savePluginSetting(prefix(self).."selected",chosen) then return false end
        self.db:savePluginSetting("shelves34_migrated",true)
        for _,kind in ipairs({"regular","magic"}) do
            local s=first[kind] or {}
            self:saveSetting("selected_"..kind.."_shelf_id",s.id)
            self:saveSetting("selected_"..kind.."_shelf_name",s.name)
            self:saveSetting("sync_"..kind.."_shelf_enabled",s.id~=nil)
        end
        local s=chosen[1] or {}
        self:saveSetting("shelf_id",s.id)
        self:saveSetting("shelf_type",s.type)
        self:saveSetting("shelf_name",s.name)
        self:saveSetting("shelf_sync_enabled",#chosen>0)
        return true
    end

    function G:showMyShelves()
        if self:_isShelfSyncRunning() or self._pending_job then
            self:showMessage(_("Sync already in progress"), 2)
            return
        end
        if not self:requireReady({require_api=true}) then return end
        if not self:isConnectionConfigured() then return self:showConnectChoices() end
        local original=self:getShelfSelections()
        local owner=scope(self,original)
        local function valid() return owner==scope(self,self:getShelfSelections()) end
        local function show(ok,lists,cachedAt)
            if not valid() then return end
            if not ok then lists={} end
            local selected,seen,items,paused={},{},{},{}
            for _,s in ipairs(original) do selected[key(s)]=true end
            for _,s in ipairs(lists) do
                if not seen[key(s)] then items[#items+1]=s end
                seen[key(s)]=true
            end
            for _,s in ipairs(original) do
                if not seen[key(s)] then
                    paused[key(s)]=true
                    items[#items+1]=s
                end
            end
            local counts={}
            local function page(n)
                local widget
                local function button(text,fn)
                    return {text=text,callback=function() UI:close(widget) if valid() and fn then fn() end end}
                end
                local rows,nav,chosen,ids={},{},{},{}
                local unique,complete=0,true
                for _,s in ipairs(items) do
                    if selected[key(s)] then
                        chosen[#chosen+1]=s
                        local cached=counts[key(s)] or self.db:getPluginSetting(prefix(self)..key(s))
                        if cached and cached.books then
                            for _,book in ipairs(cached.books) do
                                if not ids[book.bookId] then unique=unique+1 end
                                ids[book.bookId]=true
                            end
                        else complete=false end
                    end
                end
                for i=n*5+1,math.min(n*5+5,#items) do
                    local s=items[i]
                    local k=key(s)
                    local name=(selected[k] and "[x] " or "[ ] ")..(s.type=="magic" and "Magic · " or "")
                        ..(s.name or k)..(paused[k] and _(" · Paused") or "")
                    rows[#rows+1]={button(name,function()
                        if ok then selected[k]=not selected[k] counts={} end
                        page(n)
                    end)}
                end
                if n>0 then nav[#nav+1]=button(_("Previous"),function() page(n-1) end) end
                if n*5+5<#items then nav[#nav+1]=button(_("Next"),function() page(n+1) end) end
                if #nav>0 then rows[#rows+1]=nav end
                local actions={button(_("Cancel"))}
                if ok then actions[2]=button(_("Save"),function()
                    self:showMessage(self:saveShelves(chosen) and _("Selection saved. No downloads started.") or _("Cannot save shelves."),3)
                end) end
                if ok and #chosen>0 then
                    actions[3]=button(_("Count"),function()
                        if self:_isShelfSyncRunning() then return end
                        self._shelf_preview_running=true
                        self:showShelfSyncMessage(_("Counting unique books…"),2)
                        self:runAdapterRequest(function(api)
                            local success,data=fetch(api,chosen,{})
                            if not success or #data.paused>0 then return false end
                            local result={}
                            for k,manifest in pairs(data.pages) do
                                result[k]={books={}}
                                for i,b in ipairs(manifest.books) do result[k].books[i]={bookId=b.bookId} end
                            end
                            return true,result,200
                        end,function(success,result)
                            self._shelf_preview_running=nil
                            self:closeShelfSyncMessage()
                            if not valid() then return end
                            if success then counts=result else self:showMessage(_("Incomplete count. Check shelf access."),3) end
                            page(n)
                        end,nil,false,false,"shelf_count")
                    end)
                end
                rows[#rows+1]=actions
                local title=T(_("My Shelves · %1 selected"),#chosen)
                if not ok then title=title.."\n".._("Unavailable · Saved selection only")
                elseif next(counts) then title=title.."\n"..T(_("%1 unique books"),unique)
                elseif complete then title=title.."\n"..T(_("Last sync · %1 unique books"),unique)
                else title=title.."\n".._("Tap Count to check unique books.") end
                if cachedAt then title=title.."\n".._("Adapter cache").." · "..os.date("%H:%M",cachedAt) end
                widget=Dialog:new{title=title,buttons=rows}
                UI:show(widget)
            end
            page(0)
        end
        if not self:isOnline() or not self:refreshApiClient() then show(false) return end
        self:runAdapterRequest(function(api)
            local caps=api:getCapabilities() or {}
            local ok,list,code,cachedAt=api:getShelves("regular")
            if not ok then return false end
            if caps.magicShelfSync and caps.shelfDeltaV1 then
                local available,magic,magicCode,magicAt=api:getShelves("magic")
                cachedAt=cachedAt or magicAt
                if available then for _,s in ipairs(magic) do list[#list+1]=s end end
            end
            return true,list,200,{features=caps,cachedAt=cachedAt}
        end,function(ok,list,code,details)
            if valid() and details then self:rememberAdapterFeatures(details.features) end
            if ok~=nil then show(ok,list,details and details.cachedAt) end
        end,nil,false,false,"shelf_list")
    end

    function G:syncCollection(silent,opts)
        if self:_isShelfSyncRunning() or self._pending_job then
            if not silent then self:showMessage(_("Sync already in progress"), 2) end
            return
        end
        if not self:requireReady({require_api=true,silent=silent}) then return end
        if self.server_url=="" or self.username=="" or not self.enabled then
            if not silent then self:showMessage(_("Open Settings → Connection to enable and set up GrimmLink."),4) end
            return
        end
        local shelves=self:getShelfSelections()
        local primary=shelves[1]
        if not primary or not self.shelf_sync_enabled then
            if not silent then self:showMessage(_("Select shelves in My Shelves and enable Shelf Sync first."),4) end
            return
        end
        local request=opts.requested
        if request and not request.canProceed() then return end
        if not self:isOnline() or not self:refreshApiClient() then
            if not silent then self:showMessage(_("Connection not ready"),3) end
            return
        end
        local owner=scope(self,shelves)
        local function valid()
            return self.shelf_sync_enabled and owner==scope(self,self:getShelfSelections())
        end
        local bases,root={},prefix(self)
        local mark=self.db:getPluginSetting(root.."verified")
        local fast=self.api.reader_route and not (opts.skip_index or opts.force_full or opts.retry_ids or opts.previous or
            opts.requested or opts.preview or opts.repair or self.two_way_shelf_delete_sync)
        local inventory=fast and type(mark)=="table" and mark.scope==owner and mark.at
            and os.time()>=mark.at and os.time()-mark.at<86400 and mark.shelves
        if type(inventory)~="table" or #inventory~=#shelves or #shelves>128 then inventory=nil end
        if not inventory then
            for _,s in ipairs(shelves) do
                local base=self.db:getPluginSetting(root..key(s))
                if type(base)=="table" and type(base.books)=="table" and base.total==#base.books then
                    bases[key(s)]=base
                end
            end
        end
        self._shelf_preview_running=true
        if not silent then
            local checking = _("Checking selected shelves…")
            if opts.queue_summary then
                checking = _("Sync All · 2/2") .. "\n" .. opts.queue_summary .. "\n" .. checking
            end
            self:showShelfSyncMessage(checking,60,opts.queue_summary~=nil)
        end
        local function finish(message)
            self._shelf_preview_running=nil
            self:closeShelfSyncMessage()
            if message and not silent then self:showMessage(message,5) end
        end
        local function complete(c,result)
            if not valid() then return end
            local function report(reason)
                finish()
                if not valid() then return end
                if reason then result.errors[#result.errors+1]=reason end
                for i,msg in ipairs(c.paused) do result.errors[#result.errors+1]=_("Paused · ")..msg end
                result.unique,result.duplicates=#c.books,c.duplicates
                result.cachedAt=c.cachedAt
                self:_broadcastSyncResult(result)
                if not silent then self:_showSyncCompletionSummary(result) end
                if opts.on_complete then opts.on_complete(result) end
            end
            if result.cancelled or opts.repair or opts.retry_ids or (result.failed or 0)>0 or #result.errors>0 then report() return end
            local function save()
                self._edition_count=0
                for k,page in pairs(c.pages) do
                    if page.revision and (not bases[k] or bases[k].revision~=page.revision or opts.force_full)
                        and not self.db:savePluginSetting(root..k,page) then
                        report(_("Could not save shelf revision.")) return
                    end
                end
                if self.api.reader_route and #c.paused==0 then
                    local states={}
                    for _,s in ipairs(shelves) do
                        local page=c.pages[key(s)]
                        if page and page.revision then
                            states[#states+1]={kind=s.type,shelf=s.id,revision=page.revision,count=page.total}
                        end
                    end
                    self.db:savePluginSetting(root.."verified",{scope=owner,shelves=states,at=os.time(),count=#c.books})
                end
                report()
            end
            local function reconcile()
                for i,r in ipairs(c.removals) do
                    if r.file then
                        local ok=self.shelf_sync:deleteLocalBook(r,self.delete_sdr_on_book_delete,
                            self:getShelfSyncTargetDownloadDir(r.shelf_type))
                        if not ok then report(_("Failed to delete local file.")) return end
                        result.deleted=(result.deleted or 0)+1
                    else
                        if self.db:removeShelfMappingOnly(r.book_id,r.shelf_id,r.shelf_type)==false then
                            report(_("Could not unlink a shelf mapping.")) return
                        end
                    end
                end
                save()
            end
            if #c.paused>0 or c.cachedAt then save() return end
            local risky=#c.pending>0
            for i,r in ipairs(c.removals) do risky=risky or r.file end
            if not risky then reconcile() return end
            if silent or not c.confirmed then report(_("Review removals in Preview Changes.")) return end
            -- Recheck all memberships after potentially long downloads, before removal.
            self._shelf_preview_running=true
            self:runAdapterRequest(function(api) return fetch(api,shelves,{}) end,function(ok,data)
                if not valid() then finish() return end
                local fresh=ok and assemble(self,shelves,data,bases,root)
                if not fresh or fresh.signature~=c.signature or #fresh.paused>0 then
                    report(_("Shelves changed. Removals skipped.")) return
                end
                local allowed={}
                for _,r in ipairs(fresh.removals) do if r.file then allowed[rowKey(r)]=r.local_path end end
                for i,r in ipairs(c.removals) do
                    if r.file and allowed[rowKey(r)]~=r.local_path then report(_("Local files changed. Removals skipped.")) return end
                end
                if #c.pending==0 then reconcile() return end
                local queued={}
                for _,r in ipairs(fresh.pending) do queued[rowKey(r)]=r.id end
                for i,r in ipairs(c.pending) do
                    if not r.id or queued[rowKey(r)]~=r.id then report(_("Removal queue changed. Review again.")) return end
                end
                self:runAdapterRequest(function(api)
                    local done={}
                    for i,r in ipairs(c.pending) do
                        local removed=api:removeBookFromShelf(r.shelf_id,r.book_id,"regular")
                        if not removed then break end
                        done[i]=true
                    end
                    return true,done,200
                end,function(success,done)
                    if not valid() then finish() return end
                    if success then
                        for i in ipairs(done) do
                            local r=c.pending[i]
                            self.db:deletePendingShelfRemoval(r.book_id,r.shelf_id,"regular")
                        end
                    end
                    -- Remote writes invalidate this snapshot. Reconcile files on the next verified run.
                    if not success or #done<#c.pending then report(_("Some queued removals failed.")) else report() end
                end,nil,false,false,"shelf_remove")
            end,nil,false,false,"shelf_verify")
        end
        local cached=not (opts.force_full or opts.retry_ids or opts.previous or opts.requested or self.two_way_shelf_delete_sync)
        if inventory then
            self:runAdapterRequest(function(api)
                local ok,code,report=api:request("POST",api:_apiPath("/device/inventory"),inventory,nil,5)
                return ok,report,code
            end,function(ok,report,code)
                finish()
                if not valid() or ok==nil then return end
                if ok and code==200 and type(report)=="table" and report.unchanged==true and tonumber(report.cachedAt) then
                    local result={synced=0,skipped=mark.count,unique=mark.count,failed=0,errors={},
                        snapshot_unchanged=true,cachedAt=report.cachedAt}
                    self:rememberShelfResult(result)
                    if not silent then self:showMessage(_("Up to date · Adapter cache").." · "..os.date("%H:%M",report.cachedAt),3) end
                    if opts.on_complete then opts.on_complete(result) end
                    return
                end
                if not ok then
                    if not silent then self:showMessage(_("Unable to check shelf index. Retry when connected."),4) end
                    return
                end
                self.db:savePluginSetting(root.."verified",false)
                opts.skip_index=true
                self:syncCollection(silent,opts)
            end,nil,false,false,"shelf_index")
            return
        end
        self:runAdapterRequest(function(api) return fetch(api,shelves,opts.force_full and {} or bases,cached) end,
        function(ok,data)
            if not valid() or ok==nil then finish() return end
            if not ok then
                local msg=T(_("Shelf check failed: %1"),tostring(data))
                if not opts.preview then self:rememberShelfResult({errors={msg}}) end
                finish(msg) return
            end
            if not opts.preview then self:rememberAdapterFeatures(data.caps) end
            local c,err=assemble(self,shelves,data,bases,root)
            if request and c then
                if not request.canProceed() then finish() return end
                local found
                for _,book in ipairs(c.books) do
                    if book.bookId==request.book.bookId then found=book break end
                end
                if not found then
                    finish()
                    if #c.paused==0 and not opts.previous and not request.added and primary.type=="regular"
                        and data.caps.regularShelfMembershipWrite then request.offerAdd()
                    else self:showMessage(_("Check the book in My Shelves before syncing."),4) end
                    return
                end
                if found.bookFileId~=request.book.bookFileId then
                    finish(_("The primary file changed. Refresh Continue Reading.")) return
                end
            end
            if not c then finish(err) return end
            if not next(c.pages) then
                if not opts.preview then self:rememberShelfResult({errors=c.paused}) end
                finish(_("Paused · ")..table.concat(c.paused,"\n")) return
            end
            if opts.repair then
                local subset={}
                for _,book in ipairs(c.books) do
                    local id=tostring(book.bookId)
                    if c.reusable[id] and opts.repair[id]==c.reusable[id].local_path then subset[#subset+1]=book end
                end
                if #subset==0 then finish(_("No matching repairs on selected shelves.")) return end
                c.books,c.removals,c.pending=subset,{},{}
                for id,path in pairs(opts.repair) do
                    local localCopy=c.reusable[id]
                    if localCopy and localCopy.local_path==path then c.changed[id]=true end
                end
            end
            c.valid=valid
            c.run=function(confirmed)
                finish()
                if not valid() then return end
                if c.magic_dir and not self:validateMagicDownloadDirectory(c.magic_dir) then
                    finish(_("Check the Magic Shelf download folder.")) return
                end
                c.confirmed=confirmed
                self:syncShelfNow(silent,{selection_override=primary,_fetched_books=c.books,collection=c,reviewed=true,
                    retry_ids=opts.retry_ids,retry_key=opts.retry_key,suppress_completion_summary=true,
                    on_complete=function(result) complete(c,result) end})
            end
            local review=opts.preview or #c.pending>0
            if self.api.reader_route and not opts.repair then
                local updates=0
                for _,changed in pairs(c.changed) do if changed then updates=updates+1 end end
                self._edition_count=updates
                if updates>0 then
                    if silent then
                        finish()
                        if opts.on_complete then opts.on_complete({synced=0,failed=0,errors={},updates=updates}) end
                        return
                    end
                    review=true
                end
            end
            for i,r in ipairs(c.removals) do review=review or r.file end
            if not review or silent or (opts.retry_ids and not opts.preview) then c.run(false) return end
            local planOpts={preview=true,collection=c,shelf_id=primary.id,shelf_type=primary.type,
                download_dir=self:getShelfSyncTargetDownloadDir(primary.type),preloaded_remote_books=c.books,
                remote_delete_sync=false,delete_sdr=self.delete_sdr_on_book_delete,
                use_original_filename=self.shelf_use_original_filename,plan_batch_size=50}
            local function step()
                if not valid() then finish() return end
                local success,plan=pcall(self.shelf_sync.prepareSyncPlan,self.shelf_sync,planOpts)
                if not success or not plan or not plan.cleanup or #plan.result.errors>0 then
                    finish(_("Could not prepare a complete preview.")) return
                end
                if plan.plan_state then planOpts.plan_state=plan.plan_state UI:scheduleIn(0.01,step) return end
                local preview=self.shelf_sync:describePreview(plan,c.books)
                preview.removals,preview.pending=c.removals,c.pending
                plan.cleanup.remote_delete_sync=self.two_way_shelf_delete_sync
                finish()
                self:reviewShelves(primary,c.books,preview,c.signature,opts.previous,plan.cleanup,request,c)
            end
            step()
        end,nil,false,false,"shelf_books")
    end
end
return M
