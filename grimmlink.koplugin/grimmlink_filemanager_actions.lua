local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local FileManager = deps.FileManager
    local UIManager = deps.UIManager
    local _ = deps._
    local T = deps.T
    local safeToString = deps.safeToString
    local sanitizeTitle = deps.sanitizeTitle
function Grimmlink:resolveBookContextByPath(file_path)
    if self.matching and type(self.matching.resolveBookContextByPath) == "function" then
        return self.matching:resolveBookContextByPath(self, file_path)
    end

    if not file_path or file_path == "" then
        return nil
    end
    local cached = self:resolveBookByFilePath(file_path)
    local file_hash = cached and cached.file_hash or nil
    if (not file_hash or file_hash == "") and type(self.calculateBookHash) == "function" then
        local ok_hash, hash = pcall(self.calculateBookHash, self, file_path)
        if ok_hash then
            file_hash = hash
        end
    end
    local book_id = cached and cached.book_id or nil
    local book_file_id = cached and cached.book_file_id or nil
    return {
        file_path = file_path,
        file_hash = file_hash,
        book_id = book_id,
        book_file_id = book_file_id,
    }
end

function Grimmlink:syncThisBookFromPath(file_path)
    local sync = self.progress_sync or deps.ProgressSync
    if not sync then return self:showMessage(_("Progress sync unavailable"), 3) end
    return sync:syncThisBookFromPath(self, file_path)
end

function Grimmlink:pullRemoteProgressFromPath(file_path)
    local sync = self.progress_sync or deps.ProgressSync
    if not sync then return self:showMessage(_("Progress sync unavailable"), 3) end
    return sync:pullRemoteProgressFromPath(self, file_path)
end
function Grimmlink:toggleTrackingByPath(file_path)
    local context = self:resolveBookContextByPath(file_path)
    if not context then
        self:showMessage(_("No file selected"), 3)
        return
    end
    local toggled = self:toggleTracking(context.file_hash, context.file_path)
    if toggled == nil then
        self:showMessage(_("Failed to update tracking state"), 3)
        return
    end
    self:showMessage(toggled and _("Tracking enabled for this book") or _("Tracking disabled for this book"), 3)
end

function Grimmlink:matchBookByPath(file_path, options)
    if self.matching and type(self.matching.matchBookByPath) == "function" then
        return self.matching:matchBookByPath(self, file_path, options)
    end

    options = options or {}
    local force_rematch = options.force == true
    local context = self:resolveBookContextByPath(file_path)
    if not context or not context.file_hash then
        self:showMessage(_("Could not calculate book hash"), 3)
        return
    end

    local cached = self.db and self.db:getBookByHash(context.file_hash) or nil
    if cached and cached.book_id and not force_rematch then
        self:showMessage(T(_("Book already matched: %1"), cached.book_id), 3)
        return
    end

    local remote_matched = nil
    if self:isOnline() and self:isApiReady({ "getBookByHash" }) and self:refreshApiClient() then
        local ok_lookup, book = self.api:getBookByHash(context.file_hash)
        if ok_lookup and type(book) == "table" and book.id then
            remote_matched = tonumber(book.id) or book.id
        end
    end

    if remote_matched then
        self.db:saveBookCache(file_path, context.file_hash, remote_matched, sanitizeTitle(file_path), nil)
        self:showMessage(force_rematch and T(_("Re-matched by hash: %1"), remote_matched) or T(_("Matched by hash: %1"), remote_matched), 3)
        return
    end

    self:showTextInput(_("Manual Book ID"), "", _("Enter Grimmory book id"), false, function(value)
        local manual_id = tonumber(value)
        if not manual_id then
            self:showMessage(_("Invalid book id"), 3)
            return
        end
        self.db:saveBookCache(file_path, context.file_hash, manual_id, sanitizeTitle(file_path), nil)
        self:showMessage(T(_("Book mapping saved: %1"), manual_id), 3)
    end)
end

function Grimmlink:showBookDebugInfoByPath(file_path)
    local context = self:resolveBookContextByPath(file_path)
    if not context then
        self:showMessage(_("No file selected"), 3)
        return
    end
    self:showMessage(self:buildDebugInfo(context), 8)
end

function Grimmlink:buildFileManagerActionItems(path_resolver)
    local actions = self.menu_actions or deps.MenuActions
    return actions and actions:buildFileManagerActionItems(self, path_resolver) or {}
end

function Grimmlink:registerFileManagerHoldActions()
    local function resolvePathFromValue(value)
        if type(value) == "string" and value ~= "" then return value end
        if type(value) == "table" then
            for _, key in ipairs({ "path", "file", "filepath", "selected_file", "selected_path" }) do
                local candidate = value[key]
                if type(candidate) == "string" and candidate ~= "" then return candidate end
            end
        end
    end

    local function registerViaFileDialogButtons()
        local fm = self.ui
        if not fm or type(fm.addFileDialogButtons) ~= "function" then
            fm = FileManager and FileManager.instance
        end
        if not fm or type(fm.addFileDialogButtons) ~= "function" then return false end

        local function showActions(path, close_dialog)
            if type(close_dialog) == "function" then
                close_dialog()
            else
                local dialog = fm.file_chooser and fm.file_chooser.file_dialog or fm.file_dialog
                if dialog then UIManager:close(dialog) end
            end
            local dialog
            local rows = {}
            for _, item in ipairs(self:buildFileManagerActionItems(function() return path end)) do
                rows[#rows + 1] = {{ text = item.short_text, callback = function()
                    UIManager:close(dialog)
                    item.callback()
                end }}
            end
            rows[#rows + 1] = {{ text = _("Cancel"), callback = function() UIManager:close(dialog) end }}
            dialog = deps.ButtonDialog:new{ title = path:match("[^/]+$") or path, buttons = rows }
            UIManager:show(dialog)
        end

        local function row(file, is_file, _book_props, close_dialog)
            if not is_file or not self.enabled then return end
            local path = resolvePathFromValue(file)
            if path then
                return {{ text = _("GrimmLink…"), callback = function() showActions(path, close_dialog) end }}
            end
        end
        local ok, err = pcall(fm.addFileDialogButtons, fm, "grimmlink_file_dialog_primary", row)
        if not ok then
            self:logWarn("GrimmLink: failed to register FileManager file-dialog actions:", tostring(err))
            return false
        end

        return true
    end

    if registerViaFileDialogButtons() then
        return true
    end

    local ok_fm_menu, FileManagerMenu = pcall(require, "apps/filemanager/filemanagermenu")
    if not ok_fm_menu or not FileManagerMenu then
        self:logDbg("GrimmLink: FileManager hold actions unavailable")
        return false
    end
    FileManagerMenu.__grimmlink_hold_owner = self
    if FileManagerMenu.__grimmlink_hold_actions_patched then
        return true
    end

    local function resolvePathFromMenu(menu_self)
        for _, key in ipairs({ "selected_file", "selected_path", "file", "filepath", "path" }) do
            local resolved = resolvePathFromValue(menu_self[key])
            if resolved then return resolved end
        end
    end
    local orig_set_update_item_table = FileManagerMenu.setUpdateItemTable
    FileManagerMenu.setUpdateItemTable = function(menu_self)
        if type(orig_set_update_item_table) == "function" then
            pcall(orig_set_update_item_table, menu_self)
        end
        if type(menu_self) ~= "table" then
            return
        end
        menu_self.pathhold_menu_table = menu_self.pathhold_menu_table or menu_self.hold_menu_table
        if type(menu_self.pathhold_menu_table) ~= "table" then
            return
        end
        local items = menu_self.pathhold_menu_table
        for i = #items, 1, -1 do
            if type(items[i]) == "table" and items[i]._grimmlink_hold_action then table.remove(items, i) end
        end
        local owner = menu_self.__grimmlink_owner or FileManagerMenu.__grimmlink_hold_owner
        local resolved_path = resolvePathFromMenu(menu_self)
        if not resolved_path or not owner.enabled then return end
        local grimmlink_items = owner:buildFileManagerActionItems(function()
            return resolved_path
        end)
        for _, item in ipairs(grimmlink_items) do
            item._grimmlink_hold_action = true
            items[#items + 1] = item
        end
    end

    FileManagerMenu.__grimmlink_hold_actions_patched = true
    return true
end
end

return M
