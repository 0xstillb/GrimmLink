-- A reading list never schedules downloads. Missing files go through Shelf Preview.
local M = {}

local function progress(book)
    if book.page then return "p. " .. book.page end
    if book.percentage then return string.format("%.2f", book.percentage):gsub("%.?0+$", "") .. "%" end
    return nil
end

local function candidates(plugin, book)
    local paths, seen = {}, {}
    local function add(path)
        if type(path) == "string" and path ~= "" and not seen[path] then
            paths[#paths+1], seen[path] = path, true
        end
    end
    local db = plugin.db
    if book.verifiedHash and db.getBookByHash then
        local cached = db:getBookByHash(book.verifiedHash)
        add(cached and cached.file_path)
    end
    if db.getLatestBookPathByBookId then add(db:getLatestBookPathByBookId(book.bookId)) end
    if db.getShelfMappingsForBook then
        for _, mapping in ipairs(db:getShelfMappingsForBook(book.bookId) or {}) do add(mapping.local_path) end
    end
    return paths
end

function M.install(Grimmlink, deps, key, dialog)
    local _, T, UI = deps._, deps.T, deps.UIManager

    function Grimmlink:openReadingFile(path)
        if self.ui and self.ui.document then
            if self.ui.document.file == path then return self:manualPullProgress() end
            return self.ui:switchDocument(path)
        end
        require("apps/reader/readerui"):showReader(path)
    end

    local function checkShelf(plugin, book, active)
        local shelf = plugin:getActiveShelfSelection()
        if not plugin.shelf_sync_enabled or not shelf or (shelf.type ~= "regular" and not plugin.api.getShelfChanges) then
            plugin:showMessage(_("Select a regular shelf and enable Shelf Sync first."), 4)
            return
        end
        local request = {book=book}
        function request.active(selected)
            return active() and plugin.shelf_sync_enabled and selected and selected.type == shelf.type
                and selected.id == shelf.id
        end
        function request.canProceed()
            if not request.active(plugin:getActiveShelfSelection()) then return false end
            local db = plugin.db
            if shelf.type=="regular" and db.getPendingShelfRemovals then
                for i, row in ipairs(db:getPendingShelfRemovals(shelf.id, "regular") or {}) do
                    if tonumber(row.book_id) == book.bookId then
                        plugin:showMessage(_("This book has a pending removal. Review Shelf Sync first."), 4)
                        return false
                    end
                end
            end
            return true
        end
        function request.offerAdd()
            local title = T(_("Add %1 to %2 in Grimmory?"), book.title, shelf.name or tostring(shelf.id))
            dialog(title .. "\n" .. _("This changes the server shelf immediately. Downloads require a separate review."), {
                {{_("Add to Shelf"), function()
                    if not request.canProceed() or plugin:_isShelfSyncRunning() then return end
                    if not plugin:isOnline() or not plugin:refreshApiClient() then plugin:showMessage(_("Offline"), 3) return end
                    plugin._reading_shelf_write = true
                    plugin:runAdapterRequest(function(api)
                        return api:addReadingBookToShelf(tonumber(shelf.id), book.bookId)
                    end, function(ok, result, code)
                        plugin._reading_shelf_write = nil
                        if not request.active(plugin:getActiveShelfSelection()) then return end
                        if not ok then
                            plugin:showMessage(_("Could not confirm the change. Check the shelf again.")
                                .. (code and " HTTP " .. code or ""), 5)
                            return
                        end
                        plugin._shelf_books_cache = nil
                        plugin:setShelfListCache(nil)
                        request.added = true
                        plugin:previewShelf(nil, request)
                    end, nil, false, true, "reading_shelf_add")
                end}, {_("Cancel")}},
            })
        end
        plugin:previewShelf(nil, request)
    end

    function Grimmlink:showContinueReading(live)
        if not self:requireReady({require_api=false}) then return end
        local scope = key(self, "continue")
        local cache = self.db:getPluginSetting(scope)
        local db, session, document = self.db, self.current_session, self.ui and self.ui.document
        local generation = {}
        self._reading_list = generation
        local function active()
            return self.enabled and self.db == db and self._reading_list == generation
                and self.current_session == session and (self.ui and self.ui.document) == document
                and key(self, "continue") == scope
        end
        local function findFile(book, hash)
            if not hash then return end
            for i, path in ipairs(candidates(self, book)) do
                local attr = deps.lfs and deps.lfs.attributes(path)
                if (not deps.lfs or (attr and attr.mode == "file")) and self:calculateBookHash(path) == hash then
                    return path
                end
            end
        end
        local page
        local function details(book, index, offline, hash, error_text)
            if not active() then return end
            local path = findFile(book, hash)
            local lines = {book.title}
            if book.author then lines[#lines+1] = book.author end
            local amount = progress(book)
            lines[#lines+1] = book.fileFormat .. (amount and " · " .. amount or "")
            lines[#lines+1] = deps.formatTimestamp(book.lastRead)
            local rows = {}
            if path then
                if self:isProgressPaused(hash) then lines[#lines+1] = _("Position awaiting review") end
                local current = document and document.file == path
                if not current or not offline then
                    rows[1] = {{current and _("Sync Reading Progress") or _("Open Book"), function()
                        UI:nextTick(function()
                            if not active() then return end
                            if findFile(book, hash) ~= path then
                                self:showMessage(_("The local file changed. Refresh Continue Reading."), 4)
                                return
                            end
                            if not db:saveBookCache(path, hash, book.bookId, book.title, book.author) then
                                self:showMessage(_("Could not save the verified book identity."), 4)
                                return
                            end
                            self:openReadingFile(path)
                        end)
                    end}}
                else
                    lines[#lines+1] = _("Already open")
                end
            elseif offline then
                lines[#lines+1] = _("No verified local copy. Reconnect and refresh the list.")
            elseif error_text then
                lines[#lines+1] = error_text
            else
                lines[#lines+1] = _("No matching local copy.")
                rows[1] = {{_("Check Shelf Sync"), function()
                    if active() then checkShelf(self, book, active) end
                end}}
            end
            rows[#rows+1] = {{_("Back"), function() page(index) end}, {_("Close")}}
            return dialog(table.concat(lines, "\n"), rows)
        end
        local notice
        local function selectBook(book, index)
            if not active() then return end
            if notice or not self:isOnline() or not self:refreshApiClient() then
                return details(book, index, true, book.verifiedHash)
            end
            self:runAdapterRequest(function(api)
                local hash, err, code = api:resolveDownloadHash(book.bookId, nil, 15, book.bookFileId)
                return hash ~= nil, hash, code
            end, function(ok, hash, code)
                if not active() or ok == nil then return end
                if not ok then
                    if code == 403 or code == 401 then
                        db:deletePluginSetting(scope)
                        self:showMessage(_("Book access denied. Refresh Continue Reading."), 4)
                        return
                    end
                    if code == 409 or code == 404 then
                        book.verifiedHash = nil
                        db:savePluginSetting(scope, cache)
                    end
                    if code == 501 and #candidates(self, book) == 0 then
                        return details(book, index, false)
                    end
                    local message = code == 409 and _("The primary file changed. Refresh Continue Reading.")
                        or code == 501 and _("Enable hash lookup on the Adapter to verify local files.")
                        or _("Could not verify this book.") .. (code and " HTTP " .. code or "")
                    return details(book, index, false, nil, message)
                end
                book.verifiedHash = hash
                db:savePluginSetting(scope, cache)
                details(book, index, false, hash)
            end, nil, false, true, "reading_identity")
        end
        page = function(index)
            if not active() then return end
            local items = cache and cache.items or {}
            local pages = math.max(1, math.ceil(#items / 5))
            local title = T(_("Continue Reading · %1 / %2"), index, pages)
            if notice then title = title .. "\n" .. notice end
            if cache and cache.at then
                title = title .. "\n" .. T(_("Updated %1"), deps.formatTimestamp(cache.at))
                if cache.truncated then title = title .. "\n" .. _("Showing recent books only") end
                if #items == 0 then title = title .. "\n" .. _("No books in progress.") end
            end
            local rows, nav = {}, {}
            for i=(index-1)*5+1, math.min(index*5, #items) do
                local book = items[i]
                rows[#rows+1] = {{(progress(book) or book.fileFormat) .. " · " .. book.title, function() selectBook(book, index) end}}
            end
            if index > 1 then nav[#nav+1] = {_("Previous"), function() page(index-1) end} end
            if index < pages then nav[#nav+1] = {_("Next"), function() page(index+1) end} end
            if #nav > 0 then rows[#rows+1] = nav end
            rows[#rows+1] = {{_("Refresh"), function() if active() then self:showContinueReading(true) end end}, {_("Close")}}
            return dialog(title, rows)
        end
        if not self:isOnline() then
            notice = cache and _("Offline · Saved list") or _("Offline · No saved list")
            return page(1)
        end
        if not self:refreshApiClient() then self:showMessage(_("Connection not ready"),3) return end
        if (self:adapterFeatures() or {}).continueReadingV1 == false then
            notice = _("Continue Reading requires Adapter 0.4 or later.")
            return page(1)
        end
        self:runAdapterRequest(function(api) return api:getContinueReading(live) end, function(ok, result, code)
            if not active() or ok == nil then return end
            if not ok then
                if code == 401 or code == 403 then
                    if db.deletePluginSetting then db:deletePluginSetting(scope) end
                    self:showMessage(_("Reading list access denied. Test Connection first."), 4)
                    return
                end
                notice = code == 404 and _("Continue Reading requires Adapter 0.4 or later.")
                    or _("Refresh failed") .. (code and " · HTTP " .. code or "")
                if cache then notice = notice .. "\n" .. _("Saved list") end
                return page(1)
            end
            local hashes = {}
            for i, old in ipairs(cache and cache.items or {}) do
                hashes[old.bookId] = old
            end
            for i, book in ipairs(result.items) do
                local old = hashes[book.bookId]
                if old and old.bookFileId == book.bookFileId then book.verifiedHash = old.verifiedHash end
            end
            if result.cachedAt then notice=_("Adapter cache · Refresh for live data") end
            cache = {at=result.cachedAt or deps.nowUtc(), items=result.items, truncated=result.truncated}
            if not db:savePluginSetting(scope, cache) then self:showMessage(_("Could not save the offline list."), 3) end
            page(1)
        end, nil, false, true, "continue_reading")
    end
end

return M
