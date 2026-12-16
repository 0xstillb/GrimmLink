-- Preview uses the same batched planner as Shelf Sync with all writes disabled.
local M = {}

local function removalKey(item)
    return table.concat({tostring(item.shelf_id), tostring(item.shelf_type), tostring(item.book_id), tostring(item.local_path),
        tostring(item.id), tostring(item.delete_sdr)}, "\0")
end

local function context(plugin, shelf)
    return table.concat({tostring(plugin.server_url), tostring(plugin.remote_url), tostring(plugin.username),
        tostring(shelf.id), tostring(shelf.type), tostring(plugin.download_dir), tostring(plugin.shelf_use_original_filename),
        tostring(plugin.two_way_shelf_delete_sync), tostring(plugin.delete_sdr_on_book_delete)}, "\n")
end

function M.install(Grimmlink, deps)
    local UI, Dialog, _, T = deps.UIManager, deps.ButtonDialog, deps._, deps.T

    function Grimmlink:reviewShelves(selection, books, preview, settings, previous, cleanup, requested, collection)
        local plugin=self
        local details, keys = {}, {settings, cleanup.download_dir, tostring(cleanup.remote_delete_sync)}
        local function add(label, item)
            local name = item.title or item.remote_title or item.remote_filename or item.local_path or ("#" .. tostring(item.book_id))
            details[#details+1] = label .. " · " .. name
            keys[#keys+1] = table.concat({label, tostring(item.book_id), tostring(item.shelf_id), tostring(item.shelf_type),
                tostring(item.local_path or item.dest_path), tostring(item.delete_sdr), tostring(item.id)}, "\0")
        end
        for _, book in ipairs(books) do
            keys[#keys+1] = table.concat({tostring(book.bookId), tostring(book.bookFileId), tostring(book.bookHash),
                tostring(book.fileRevision), tostring(book.fileName), tostring(book.fileSizeKb), tostring(book.fileFormat), tostring(book.title),
                tostring(book.seriesName), tostring(book.seriesNumber), tostring(book.language), tostring(book.author)}, "\0")
        end
        for i,item in ipairs(preview.downloads) do
            add(item.previous_path and _("New edition · keep original") or _("Download"),item)
        end
        for i, item in ipairs(preview.updates) do add(_("Update mapping"), item) end
        for i, item in ipairs(preview.removals) do
            add(item.file and _("Local cleanup candidate") or _("Unlink only"), item)
        end
        for i, item in ipairs(preview.pending) do add(_("Queued shelf removal"), item) end
        table.sort(keys)
        local signature = table.concat(keys, "\n")
        if previous and previous == signature then
            if collection then return collection.run(true) end
            -- A long download can outlive the preview. Never drain new removals in this run.
            local pending, removals = {}, {}
            for _, row in ipairs(preview.pending) do pending[removalKey(row)] = true end
            for _, row in ipairs(preview.removals) do removals[removalKey(row)] = row.file end
            return plugin:syncShelfNow(false, {
                selection_override=selection, _fetched_books=books, reviewed=true,
                allow_pending=function(row) return pending[removalKey(row)] end,
                allow_cleanup=function(row, file) return removals[removalKey(row)] == file end,
            })
        end
        local lines = {
            T(_("Preview · %1"), selection.name or tostring(selection.id)),
            T(_("Downloads: %1 · %2 MB"), #preview.downloads, string.format("%.1f", preview.kb/1024)),
            T(_("Mapping or metadata updates: %1"), #preview.updates),
            T(_("Local cleanup candidates: %1 · Queued shelf removals: %2"), #preview.removals, #preview.pending),
        }
        if collection then
            if self.api and self.api.reader_route then
                local available=self:getAvailableDiskBytes(cleanup.download_dir)
                if available then
                    lines[#lines+1]=T(_("Free: %1 MB · Allow up to %2 MB including temporary files"),
                        math.floor(available/1048576),math.ceil(2*preview.kb/1024))
                end
                local changed=0
                for _,item in ipairs(preview.downloads) do if item.previous_path then changed=changed+1 end end
                if changed>0 then lines[#lines+1]=T(_("New editions: %1 · Old files kept"),changed) end
            end
            if collection.cachedAt then lines[#lines+1]=_("Adapter cache").." · "..os.date("%H:%M",collection.cachedAt) end
            lines[1]=T(_("Preview · %1 unique books · %2 duplicates"),#books,collection.duplicates)
            for i,msg in ipairs(collection.paused) do lines[#lines+1]=_("Paused · ")..msg end
        end
        if previous then table.insert(lines, 2, _("Changes detected. Review the new plan before syncing.")) end
        if preview.unknown > 0 then lines[#lines+1]=T(_("Size unknown for %1 downloads"),preview.unknown) end
        local removing=false
        for _,r in ipairs(preview.removals) do removing=removing or r.file end
        if removing then
            lines[#lines+1] = cleanup.delete_sdr and _("Managed files and .sdr folders may be removed.")
                or _("Managed files may be removed. .sdr folders are kept.")
        end
        local function page(index)
            local widget
            local function button(text, fn)
                return {text=text, callback=function()
                    UI:close(widget)
                    if fn then fn() end
                end}
            end
            local rows, nav = {}, {}
            local count=math.ceil(#details/5)
            local title=table.concat(lines, "\n")
            if index > 0 then
                title=T(_("Shelf changes · %1 / %2"),index,count)
                title=title .. "\n\n" .. table.concat(details,"\n",(index-1)*5+1,math.min(index*5,#details))
                nav[#nav+1]=button(_("Summary"),function() page(0) end)
                if index>1 then nav[#nav+1]=button(_("Previous"),function() page(index-1) end) end
                if index<count then nav[#nav+1]=button(_("Next"),function() page(index+1) end) end
            elseif count>0 then
                rows[#rows+1]={button(_("View changes"),function() page(1) end)}
                nav[#nav+1]=button(_("Verify and Sync"),function() plugin:previewShelf(signature, requested) end)
            else
                title=title .. "\n" .. _("Everything is up to date.")
            end
            rows[#rows+1]=nav
            nav[#nav+1]=button(_("Cancel"))
            widget=Dialog:new{title=title,buttons=rows}
            UI:show(widget)
        end
        page(0)
    end

    function Grimmlink:previewShelf(previous, requested)
        if self.api and self.api.getShelfChanges then
            return self:syncCollection(false,{preview=true,previous=previous,requested=requested})
        end
        if self:_isShelfSyncRunning() then self:showMessage(_("Shelf sync is already running."),2) return end
        if not self:requireReady({require_api=true}) then return end
        local selection=self:getActiveShelfSelection()
        if not self.shelf_sync_enabled or not selection or selection.type~="regular" then
            self:showMessage(_("Select a regular shelf and enable Shelf Sync first."),4)
            return
        end
        if not self:isOnline() or not self:refreshApiClient() then self:showMessage(_("Connection not ready"),3) return end
        local scope=context(self,selection)
        if requested and not requested.canProceed() then return end
        local function valid()
            local selected=self:getActiveShelfSelection()
            return self.shelf_sync_enabled and selected and context(self,selected)==scope
                and (not requested or requested.active(selected))
        end
        local function finish(message)
            self._shelf_preview_running=nil
            self:closeShelfSyncMessage()
            if message then self:showMessage(message,4) end
        end
        self._shelf_preview_running=true
        self:showShelfSyncMessage(_("Checking shelf changes…"),2)
        local features=self:adapterFeatures()
        self:runAdapterRequest(function(api)
            local caps=features or (api.getCapabilities and api:getCapabilities())
            if caps and caps.regularShelfList==false then return false,"Regular shelf unavailable",501 end
            local ok, books, code=api:getShelfBooks(selection.id,"regular",caps and caps.shelfSnapshotV1)
            return ok,books,code,{features=caps}
        end,function(ok,books,code,details)
            if not valid() or ok==nil then finish() return end
            if not ok then finish(T(_("Preview failed: %1"),tostring(books or code))) return end
            local caps=details and details.features or features
            if not features then self:rememberAdapterFeatures(caps) end
            if requested then
                if not requested.canProceed() then finish() return end
                local found
                for i, book in ipairs(books) do
                    if book.bookId == requested.book.bookId then found=book break end
                end
                if not found then
                    finish()
                    if previous or requested.added then
                        self:showMessage(_("The book is no longer on this shelf. Refresh Continue Reading."), 4)
                    elseif caps and caps.regularShelfMembershipWrite == true then
                        requested.offerAdd(selection)
                    else
                        self:showMessage(_("Add this book to the selected shelf in Grimmory first."), 4)
                    end
                    return
                end
                if found.bookFileId ~= requested.book.bookFileId then
                    finish(_("The primary file changed. Refresh Continue Reading."))
                    return
                end
            end
            local opts={preview=true, shelf_id=selection.id, shelf_type="regular",
                download_dir=self:getShelfSyncTargetDownloadDir("regular"),
                use_original_filename=self.shelf_use_original_filename, preloaded_remote_books=books,
                remote_delete_sync=self.two_way_shelf_delete_sync==true and not (caps and caps.regularShelfMembershipWrite==false),
                delete_sdr=self.delete_sdr_on_book_delete, selected_shelf_ids_by_type=self:getSelectedShelfIdsByType(selection),
                plan_batch_size=math.max(10, tonumber(self.shelf_plan_batch_size) or 50)}
            local function step()
                if not valid() then finish() return end
                local success,plan=pcall(self.shelf_sync.prepareSyncPlan,self.shelf_sync,opts)
                if not success or not plan or not plan.cleanup or #(plan.result.errors or {})>0 then
                    finish(_("Could not prepare a complete preview. No changes were applied."))
                    return
                end
                if plan.plan_state then
                    opts.plan_state=plan.plan_state
                    UI:scheduleIn(0.01,step)
                    return
                end
                finish()
                if requested and not requested.canProceed() then return end
                self:reviewShelves(selection,books,self.shelf_sync:describePreview(plan,books),scope,previous,plan.cleanup,requested)
            end
            step()
        end,nil,false,false,"shelf_preview")
    end
end

return M
